#!/usr/bin/env bash
# AWS 본측정 묶음 러너 (docs/infra/AWS_BENCH_LAB.md §6). 묶음 하나씩 돌리고, 끝나면 ~/lab/phase-<name>.done에 종료 코드를 남긴다.
#   nohup setsid ~/lab/phase.sh <t3a|t3b|fault|t4a|t4b|t4c|t4d> > ~/lab/phase-<name>.log 2>&1 &
# verify FAIL, SUMMARY 없음, 앱 기동 실패면 그 자리에서 멈춘다 (die).
set -uo pipefail
name=$1
cd ~/todongsan
S=scripts/bench/settlement; R=scripts/bench/resilience
CSV=reports/bench/settlement/results.csv
AFTER=$(git rev-parse --short=7 HEAD)
METRICS="--management.endpoints.web.exposure.include=health,metrics --server.tomcat.mbeanregistry.enabled=true"
OFF="--market.prediction.admission.max-in-flight-per-market=0 --market.prediction.admission.max-in-flight-total=0 --market.prediction.batch-confirm.enabled=false"
DONE=~/lab/phase-$name.done
rm -f "$DONE"
log() { echo "[$(date +%T)] $*"; }
die() { log "ABORT: $*"; echo 1 > "$DONE"; exit 1; }
trap 'rc=$?; [ -f "$DONE" ] || echo "$rc" > "$DONE"' EXIT
last_verify() { tail -1 "$CSV" | awk -F, '{print $(NF-1)}'; }
start_apps() { # <version> <mode> <key> [market args]
  BENCH_APP_VERSION=$1 MARKET_APP_ARGS="${4:-}" $S/apps.sh start "$2" "$3" > /dev/null || die "apps start $*"
}
one_run() { # <run> <N> <label>  (run 번호 대역을 비우고 1회, verify PASS가 아니면 멈춤)
  $S/cleanup.sh run "$1" > /dev/null || die "cleanup run $1"
  BENCH_POLL_TIMEOUT_SEC=${BENCH_POLL_TIMEOUT_SEC:-900} $S/run.sh "$1" "$2" 50 "$3" | tail -1
  [ "$(last_verify)" = PASS ] || die "verify $(last_verify) label=$3"
}
check_summary() { # <resilience out dir>
  grep -q SUMMARY "reports/bench/resilience/$1/analysis.txt" 2> /dev/null || die "no SUMMARY in $1"
}

log "phase=$name after=$AFTER"
case "$name" in
  t3a) # sync / async+member_id, N=1,000, 5라운드 (설정마다 warmup 1회)
    $S/seed.sh members > /dev/null
    BENCH_CONFIGS="sync na;async member_id" $S/suite.sh 5 50 1000 || die "suite"
    n_fail=$(tail -12 "$CSV" | awk -F, '$(NF-1) != "PASS"' | wc -l)
    [ "$n_fail" -eq 0 ] || die "suite verify fail rows=$n_fail"
    ;;
  t3b) # 1만 명 정산, before(85a05c7) / after 번갈아 5회. 재기동 후 warmup N=1,000 (로컬 ⑨ 방식)
    for i in 1 2 3 4 5; do
      for v in 85a05c7 "$AFTER"; do
        start_apps "$v" async member_id
        one_run 1 1000 "t3b-warmup-$v"
        one_run 2 10000 "t3b-$v-r$i"
      done
    done
    ;;
  fault) # 정합성 확인용 각 1회 (N=10,000: AWS에선 1,000이 1.5초에 끝나 장애가 처리 도중에 걸리지 않음). run이 시작되면 fault.sh가 정산 시작을 기다렸다가 주입
    start_apps "$AFTER" async member_id
    for spec in "3 outage 150" "4 outage-mp 60" "5 connect-stop 60"; do
      read -r run kind sec <<< "$spec"
      $S/cleanup.sh run "$run" > /dev/null
      BENCH_POLL_TIMEOUT_SEC=1800 $S/run.sh "$run" "${FAULT_N:-10000}" 50 "fault-$kind" > ~/lab/fault-$kind.log 2>&1 &
      pid=$!
      $S/fault.sh "$kind" "$run" "$sec" || { $S/fault.sh clear; die "fault $kind"; }
      wait "$pid"
      $S/fault.sh clear > /dev/null
      tail -1 ~/lab/fault-$kind.log
      [ "$(last_verify)" = PASS ] || die "fault $kind verify $(last_verify)"
      # 장애가 처리 도중에 걸렸는지: 완료 시각(market_done_ms)이 장애 시간보다 길어야 한다
      done_ms=$(tail -1 "$CSV" | cut -d, -f12)
      [ "${done_ms%.*}" -ge $((sec * 1000)) ] || die "fault $kind did not overlap (market_done_ms=$done_ms < ${sec}s)"
    done
    ;;
  t4a) # 몰림 보호: 인기 50/s + 다른 마켓 5/s + 조회 10/s. before = 한도·묶음 없음, after = 기본값
    start_apps "$AFTER" async member_id "$METRICS"
    SWEEP_BATCH_CONFIGS="$(for i in 1 2 3 4 5; do printf 'before:false:50:0:0 after:true:50:16:24 '; done)" \
      $R/sweep-batch.sh 201 || die "sweep-batch t4a"
    for r in $(seq 201 210); do ls -d reports/bench/resilience/$r-* > /dev/null 2>&1 || die "missing run $r"; check_summary "$(basename "$(ls -d reports/bench/resilience/$r-*)")"; done
    # 교차 확인: 원래 코드(e6d1505, 한도·묶음 없음)로 1회
    BENCH_APP_VERSION=e6d1505 ONLY_MARKET=1 MARKET_APP_ARGS="$METRICS" $S/apps.sh start async member_id > /dev/null || die "start e6d1505"
    $R/spend-stall.sh 211 0 before-e6d1505 50 5 > /dev/null 2>&1
    check_summary 211-before-e6d1505
    grep SUMMARY reports/bench/resilience/211-before-e6d1505/analysis.txt
    start_apps "$AFTER" async member_id "$METRICS"
    ;;
  t4a2) # T4-a·T4-b 재측정 (한 sweep에 before / off816 / after): 50/s가 AWS에선 과부하가 아님 → AWS 마켓 한계의 약 2배(T4A_RATE)로. 회원 풀 15,000 안에 들도록 DURATION을 줄인다
    : "${T4A_RATE:?T4A_RATE}"; export DURATION="${DURATION:-50s}"
    start_apps "$AFTER" async member_id "$METRICS"
    SWEEP_RATE=$T4A_RATE SWEEP_BATCH_CONFIGS="$(for i in 1 2 3 4 5; do printf 'before:false:50:0:0 off816:false:50:8:16 after:true:50:16:24 '; done)" \
      $R/sweep-batch.sh 221 || die "sweep-batch t4a2"
    for r in $(seq 221 235); do check_summary "$(basename "$(ls -d reports/bench/resilience/$r-* 2> /dev/null | head -1)")"; done
    BENCH_APP_VERSION=e6d1505 ONLY_MARKET=1 MARKET_APP_ARGS="$METRICS" $S/apps.sh start async member_id > /dev/null || die "start e6d1505"
    $R/spend-stall.sh 236 0 before-e6d1505-r$T4A_RATE "$T4A_RATE" 5 > /dev/null 2>&1
    check_summary 236-before-e6d1505-r$T4A_RATE
    grep SUMMARY reports/bench/resilience/236-before-e6d1505-r$T4A_RATE/analysis.txt
    start_apps "$AFTER" async member_id "$METRICS"
    ;;
  t4b) # 인기 마켓 처리량 100/s. before = 묶음 끔 + 8/16, after = 묶음 켬 + 16/24
    start_apps "$AFTER" async member_id "$METRICS"
    SWEEP_RATE=100 SWEEP_BATCH_CONFIGS="$(for i in 1 2 3 4 5; do printf 'off816:false:50:8:16 on1624:true:50:16:24 '; done)" \
      $R/sweep-batch.sh 301 || die "sweep-batch t4b"
    for r in $(seq 301 310); do check_summary "$(basename "$(ls -d reports/bench/resilience/$r-* 2> /dev/null | head -1)")"; done
    ;;
  t4c) # MP 30초 정지: 서킷 끔·5초 / 켬·2초. 입장 한도·묶음은 꺼서 ⑳(0691c1a)과 같은 조건
    SWEEP_EXTRA_ARGS="$OFF" SWEEP_CB_CONFIGS="$(for i in 1 2 3 4 5; do printf 'A-off-5s:false:5000:25 B-on-2s:true:2000:25 '; done)" \
      $R/sweep-cb.sh 401 || die "sweep-cb t4c"
    for r in $(seq 401 410); do ls -d reports/bench/resilience/$r-* > /dev/null 2>&1 || die "missing run $r"; done
    ;;
  t4d) # 확정 트랜잭션 시간 분해 (㉔ 9fd91d2와 같은 조건: 묶음 없음, 입장 한도 8/16), 10/s · 25/s 각 3회
    ONLY_MARKET=1 MARKET_APP_ARGS="$METRICS --market.prediction.batch-confirm.enabled=false --market.prediction.admission.max-in-flight-per-market=8 --market.prediction.admission.max-in-flight-total=16" $S/apps.sh start async member_id > /dev/null || die "start t4d"
    for i in 1 2 3; do
      $R/confirm-breakdown.sh $((500 + i)) 10 | tail -3
      $R/confirm-breakdown.sh $((510 + i)) 25 | tail -3
    done
    start_apps "$AFTER" async member_id "$METRICS"
    ;;
  *) die "unknown phase $name" ;;
esac
log "phase=$name done"
echo 0 > "$DONE"
