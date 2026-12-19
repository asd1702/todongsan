package com.todongsan.marketservice.market.service;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.catchThrowable;
import static org.mockito.ArgumentMatchers.any;
import static org.mockito.ArgumentMatchers.anyString;
import static org.mockito.ArgumentMatchers.eq;
import static org.mockito.ArgumentMatchers.nullable;
import static org.mockito.Mockito.doAnswer;
import static org.mockito.Mockito.mockingDetails;
import static org.mockito.Mockito.when;

import com.todongsan.marketservice.global.exception.CustomException;
import com.todongsan.marketservice.market.client.MemberPointClient;
import com.todongsan.marketservice.market.client.MemberPointTransactionStatus;
import com.todongsan.marketservice.market.client.MemberPointTransactionStatusResponse;
import com.todongsan.marketservice.market.debug.MarketPredictionDeadlockDebug;
import com.todongsan.marketservice.market.dto.request.ConfirmMarketResultRequest;
import com.todongsan.marketservice.market.dto.request.CreatePredictionRequest;
import com.todongsan.marketservice.market.dto.request.VoidMarketRequest;
import java.math.BigDecimal;
import java.time.LocalDate;
import java.time.LocalDateTime;
import java.util.List;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.test.context.ActiveProfiles;
import org.springframework.test.context.bean.override.mockito.MockitoBean;
import org.springframework.test.context.bean.override.mockito.MockitoSpyBean;

/**
 * 예측 생성(TX1)이 마켓 상태를 확인한 뒤 예측을 기록하기 전에 무효 처리나 결과 확정이 끝나는 경우.
 * 지켜야 할 것: 포인트가 차감됐다면 예측은 확정되거나 환불돼야 한다. 차감만 남으면 안 된다.
 * 시간에 기대지 않고, TX1의 관측 지점에서 멈춰 두 트랜잭션의 순서를 고정한다.
 */
@SpringBootTest
@ActiveProfiles("mysqlit")
class PredictionMarketCloseRaceTest {

    private static final long MARKET_ID = 900L;
    private static final long OPTION_ID = 9001L;
    private static final long MEMBER_ID = 1L;
    private static final String KEY = "MARKET_PREDICTION_SPEND:market:%d:member:%d".formatted(MARKET_ID, MEMBER_ID);

    @Autowired private MarketPredictionService predictionService;
    @Autowired private AdminMarketService adminMarketService;
    @Autowired private PredictionSpendReconciliationService reconciliationService;
    @Autowired private JdbcTemplate jdbcTemplate;
    @MockitoBean private MemberPointClient memberPointClient;
    @MockitoSpyBean private MarketPredictionDeadlockDebug phases;

    private final CountDownLatch paused = new CountDownLatch(1);
    private final CountDownLatch resume = new CountDownLatch(1);

    @BeforeEach
    void setUp() {
        for (String table : List.of("market_outbox_event", "market_price_history", "market_reputation_update",
                "market_refund_detail", "market_settlement_detail", "market_settlement", "market_void",
                "market_prediction", "market_option", "market")) {
            jdbcTemplate.update("DELETE FROM " + table);
        }
        // MP는 정상이다: 차감에 성공하고, 거래를 조회하면 처리됨으로 답한다
        when(memberPointClient.getTransactionStatus(anyString())).thenReturn(new MemberPointTransactionStatusResponse(
                KEY, MemberPointTransactionStatus.PROCESSED, MEMBER_ID, "SPEND_MARKET", new BigDecimal("100.00"),
                "MARKET_PREDICTION", null, null, LocalDateTime.now(), null));
    }

    @Test
    void 대조군_겹치지_않으면_무효_처리된_마켓에는_차감하지_않는다() {
        insertMarket(LocalDateTime.now().plusDays(1));
        voidMarket();

        assertThat(predict()).isEqualTo("REJECTED");
        assertThat(spendCount()).isZero();
    }

    @Test
    void 대조군_차감_결과를_모르는_예측이_있으면_무효_처리를_거절한다() {
        insertMarket(LocalDateTime.now().plusDays(1));
        insertPrediction("POINT_PENDING");

        assertThat(catchThrowable(this::voidMarket)).isInstanceOf(CustomException.class);
        assertThat(marketStatus()).isEqualTo("ACTIVE");
    }

    @Test
    void 상태_확인과_기록_사이에_무효_처리되면_차감만_남지_않아야_한다() throws Exception {
        insertMarket(LocalDateTime.now().plusDays(1));

        String outcome = predictWhile(this::voidMarket);
        assertThat(marketStatus()).isEqualTo("VOIDED");
        reconcileThreeTimes();
        adminMarketService.refundMarket(MARKET_ID);

        assertNoOrphanSpend("REFUNDED", "REFUND_PENDING", "REFUND_UNKNOWN");
        assertThat(outcome).isEqualTo("REJECTED");
    }

    @Test
    void 실패한_예측을_다시_시도하는_중에_무효_처리되어도_차감만_남지_않아야_한다() throws Exception {
        insertMarket(LocalDateTime.now().plusDays(1));
        insertPrediction("FAILED");

        String outcome = predictWhile(this::voidMarket);
        assertThat(marketStatus()).isEqualTo("VOIDED");
        reconcileThreeTimes();
        adminMarketService.refundMarket(MARKET_ID);

        assertNoOrphanSpend("REFUNDED", "REFUND_PENDING", "REFUND_UNKNOWN");
        assertThat(outcome).isEqualTo("REJECTED");
        assertThat(predictionStatus()).isEqualTo("FAILED");
    }

    @Test
    void 예측이_먼저_마켓을_잠그면_무효_처리는_기다렸다가_미확정_예측을_보고_거절된다() throws Exception {
        insertMarket(LocalDateTime.now().plusDays(1));
        CompletableFuture<Throwable> voidResult = new CompletableFuture<>();
        pauseAt("PREDICTION_INSERT_BEFORE");
        // 무효 처리 결과가 나올 때까지 차감을 붙잡아, 무효 처리가 POINT_PENDING 상태를 보게 한다
        doAnswer(invocation -> {
            voidResult.get(30, TimeUnit.SECONDS);
            return null;
        }).when(memberPointClient).spend(any());

        CompletableFuture<String> prediction = CompletableFuture.supplyAsync(this::predict);
        assertThat(paused.await(10, TimeUnit.SECONDS)).isTrue();
        CompletableFuture.runAsync(() -> voidResult.complete(catchThrowable(this::voidMarket)));
        Thread.sleep(500);
        boolean voidWaited = !voidResult.isDone();
        resume.countDown();

        assertThat(prediction.get(30, TimeUnit.SECONDS)).isEqualTo("CONFIRMED");
        assertThat(voidWaited).isTrue();
        assertThat(voidResult.get()).isInstanceOf(CustomException.class);
        assertThat(marketStatus()).isEqualTo("ACTIVE");
        assertThat(spendCount()).isEqualTo(1);
    }

    @Test
    void 상태_확인과_기록_사이에_결과가_확정되면_차감만_남지_않아야_한다() throws Exception {
        LocalDateTime closeAt = LocalDateTime.now().plusSeconds(3);
        insertMarket(closeAt);

        String outcome = predictWhile(() -> {
            sleepUntil(closeAt.plusSeconds(1));
            ConfirmMarketResultRequest request = new ConfirmMarketResultRequest();
            request.setResultOptionId(OPTION_ID);
            adminMarketService.confirmMarketResult(MARKET_ID, request);
        });
        assertThat(marketStatus()).isEqualTo("CLOSED");
        reconcileThreeTimes();

        assertNoOrphanSpend("CONFIRMED", "SETTLED", "REFUNDED");
        assertThat(outcome).isEqualTo("REJECTED");
    }

    /** 예측 요청을 TX1 상태 확인 직후에 세워 두고 action을 커밋한 다음 이어서 진행한다 */
    private String predictWhile(Runnable action) throws Exception {
        pauseAt("PREDICTION_EXISTING_LOOKUP_AFTER");
        CompletableFuture<String> prediction = CompletableFuture.supplyAsync(this::predict);
        assertThat(paused.await(10, TimeUnit.SECONDS)).isTrue();
        try {
            action.run();
        } finally {
            resume.countDown();
        }
        return prediction.get(30, TimeUnit.SECONDS);
    }

    private void pauseAt(String phase) {
        doAnswer(invocation -> {
            paused.countDown();
            assertThat(resume.await(30, TimeUnit.SECONDS)).isTrue();
            return invocation.callRealMethod();
        }).when(phases).phase(eq(phase), nullable(Long.class));
    }

    private String predict() {
        CreatePredictionRequest request = new CreatePredictionRequest();
        request.setMarketOptionId(OPTION_ID);
        request.setPointAmount(new BigDecimal("100.00"));
        try {
            return String.valueOf(predictionService.createPrediction(MARKET_ID, MEMBER_ID, KEY, request).getStatus());
        } catch (CustomException e) {
            return "REJECTED";
        }
    }

    private void voidMarket() {
        adminMarketService.voidMarket(MARKET_ID, new VoidMarketRequest("ADMIN_ERROR", "race test"));
    }

    /** 대사는 3분 지난 POINT_PENDING만 본다. 시각을 당겨 세 번 돌린다 */
    private void reconcileThreeTimes() {
        for (int i = 0; i < 3; i++) {
            jdbcTemplate.update("UPDATE market_prediction SET updated_at = ?", LocalDateTime.now().minusMinutes(10));
            reconciliationService.reconcile(100);
        }
    }

    private void assertNoOrphanSpend(String... resolved) {
        if (spendCount() == 0) {
            return;
        }
        assertThat(predictionStatus()).as("포인트가 차감된 예측의 최종 상태").isIn((Object[]) resolved);
    }

    private long spendCount() {
        return mockingDetails(memberPointClient).getInvocations().stream()
                .filter(invocation -> invocation.getMethod().getName().equals("spend")).count();
    }

    private String predictionStatus() {
        return jdbcTemplate.queryForList("SELECT status FROM market_prediction WHERE market_id = ?", String.class, MARKET_ID)
                .stream().findFirst().orElse("없음");
    }

    private String marketStatus() {
        return jdbcTemplate.queryForObject("SELECT status FROM market WHERE id = ?", String.class, MARKET_ID);
    }

    private static void sleepUntil(LocalDateTime time) {
        try {
            Thread.sleep(Math.max(0, java.time.Duration.between(LocalDateTime.now(), time).toMillis()));
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            throw new IllegalStateException(e);
        }
    }

    private void insertPrediction(String status) {
        LocalDateTime now = LocalDateTime.now();
        jdbcTemplate.update("""
                INSERT INTO market_prediction (market_id, option_id, member_id, point_amount, status,
                                               point_spend_idempotency_key, attempt_no, created_at, updated_at)
                VALUES (?, ?, ?, 100.00, ?, ?, 1, ?, ?)
                """, MARKET_ID, OPTION_ID, MEMBER_ID, status, KEY + ":attempt:1", now, now);
    }

    private void insertMarket(LocalDateTime closeAt) {
        LocalDateTime now = LocalDateTime.now();
        jdbcTemplate.update("""
                INSERT INTO market (id, title, category, answer_type, judge_data_source, judge_criteria, judge_date,
                                    status, close_at, total_pool, initial_virtual_liquidity, created_by, created_at, updated_at)
                VALUES (?, 'Close Race Market', 'PRICE_INDEX', 'MULTIPLE_CHOICE', 'TEST', 'TEST', ?, 'ACTIVE', ?,
                        0.00, 200.00, 1, ?, ?)
                """, MARKET_ID, LocalDate.now(), closeAt, now, now);
        for (int i = 0; i < 2; i++) {
            jdbcTemplate.update("""
                    INSERT INTO market_option (id, market_id, option_code, option_text, display_order, virtual_pool_amount,
                                               real_pool_amount, total_contract_quantity, current_price, prediction_count,
                                               is_result, created_at, updated_at)
                    VALUES (?, ?, ?, ?, ?, 100.00, 0.00, 0.00000000, 0.50000000, 0, FALSE, ?, ?)
                    """, OPTION_ID + i, MARKET_ID, "O" + i, "O" + i, i + 1, now, now);
        }
    }
}
