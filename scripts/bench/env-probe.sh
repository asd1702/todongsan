#!/usr/bin/env bash
# 실험 환경 측정: 로컬과 AWS의 수치 차이를 설명할 기준값 (docs/infra/AWS_BENCH_LAB.md §3)
#
#   ./scripts/bench/env-probe.sh            # BENCH_TARGET(local|aws)에 맞게 실행
#   PROBE_N=2000 ./scripts/bench/env-probe.sh
#
# 앱을 멈춘 상태에서 실행한다 (apps.sh stop). 측정 항목:
#   fsync   : MySQL 데이터 디렉터리에 4KB 동기 쓰기 N회 (dd oflag=dsync) → 1회 평균 ms
#   commit  : 같은 세션에서 INSERT 1행 + COMMIT을 N회. 서버가 잰 COMMIT 평균·최대 ms
#             (performance_schema statement/sql/commit, 결과 ⑨⑪의 COMMIT 평균과 같은 기준)
#             + 클라이언트가 잰 (INSERT + COMMIT) 1회 평균 ms (왕복 2번 포함)
#   rtt     : 러너 → DB "SELECT 1" N회 1회 평균 ms. local은 docker exec 소켓 경로라 참고용
#             aws는 호스트 간 ping 평균도 잰다 (앱 → DB, Market → MP, loadgen → Market)
# 결과: reports/bench/env/<시각>-<target>/probe.txt, env.txt
set -euo pipefail
export MSYS_NO_PATHCONV=1

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/target.sh
. "$DIR/lib/target.sh"
N="${PROBE_N:-1000}"
OUT="$DIR/../../reports/bench/env/$(date +%Y%m%d-%H%M%S)-$BENCH_TARGET"
mkdir -p "$OUT"
PROBE="$OUT/probe.txt"

now_ms() { date +%s%3N; }
say() { echo "$*" | tee -a "$PROBE"; }

say "# env-probe target=$BENCH_TARGET N=$N $(date '+%F %T')"

for which in market mp; do
  read -r container _ _ <<< "$(_bench_db "$which")"
  host=$([ "$which" = market ] && echo db-market || echo db-mp)

  # fsync: MySQL 데이터 디렉터리(같은 볼륨)에 4KB 동기 쓰기
  dd_out=$(bench_docker "$host" exec "$container" sh -c \
    "dd if=/dev/zero of=/var/lib/mysql/.env-probe bs=4k count=$N oflag=dsync 2>&1; rm -f /var/lib/mysql/.env-probe" | tail -1)
  dd_sec=$(echo "$dd_out" | grep -oE 'copied, [0-9.]+ s' | grep -oE '[0-9.]+')
  say "$which fsync_avg_ms=$(awk -v s="$dd_sec" -v n="$N" 'BEGIN { printf "%.3f", s * 1000 / n }') ($dd_out)"

  # commit: 같은 세션에서 INSERT + COMMIT × N, 서버 기준 COMMIT 시간
  sql_file="$OUT/commit-$which.sql"
  {
    echo "CREATE DATABASE IF NOT EXISTS bench_probe;"
    echo "CREATE TABLE IF NOT EXISTS bench_probe.t (id BIGINT AUTO_INCREMENT PRIMARY KEY, v INT NOT NULL);"
    echo "SET autocommit = 0;"
    for _ in $(seq 1 "$N"); do echo "INSERT INTO bench_probe.t (v) VALUES (1); COMMIT;"; done
    echo "SELECT COUNT_STAR, ROUND(AVG_TIMER_WAIT / 1e9, 3), ROUND(MAX_TIMER_WAIT / 1e9, 3)
          FROM performance_schema.events_statements_summary_by_thread_by_event_name
          WHERE THREAD_ID = PS_CURRENT_THREAD_ID() AND EVENT_NAME = 'statement/sql/commit';"
  } > "$sql_file"
  t0=$(now_ms)
  read -r cnt avg max <<< "$(bench_mysql "$which" -N < "$sql_file" 2> /dev/null | tail -1)"
  t1=$(now_ms)
  bench_mysql "$which" -e "DROP DATABASE IF EXISTS bench_probe;" > /dev/null 2>&1
  rm -f "$sql_file"
  say "$which commit_server count=$cnt avg_ms=$avg max_ms=$max"
  say "$which insert_commit_client_avg_ms=$(awk -v a="$t0" -v b="$t1" -v n="$N" 'BEGIN { printf "%.3f", (b - a) / n }')"

  # rtt: 러너 → DB, 같은 세션에서 SELECT 1 × N
  t0=$(now_ms)
  for _ in $(seq 1 "$N"); do echo "SELECT 1;"; done | bench_mysql "$which" -N > /dev/null 2>&1
  t1=$(now_ms)
  say "$which select1_from_runner_avg_ms=$(awk -v a="$t0" -v b="$t1" -v n="$N" 'BEGIN { printf "%.3f", (b - a) / n }')"
done

if [ "$BENCH_TARGET" = aws ]; then
  ping_avg() { # ping_avg <from> <to> → 평균 ms
    local cmd="ping -q -c 50 -i 0.2 $2 | awk -F/ '/^rtt|^round-trip/ {print \$5}'"
    if [ "$1" = loadgen ]; then bash -c "$cmd"; else _bench_ssh "$1" "$cmd"; fi
  }
  for pair in "app-market market-mysql" "app-mp member-point-mysql" "app-market member-point-service" "loadgen market-service"; do
    read -r from to <<< "$pair"
    say "ping $from->$to avg_ms=$(ping_avg "$from" "$to")"
  done
fi

bench_record_env "$OUT/env.txt"
echo "→ $OUT"
