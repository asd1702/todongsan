# shellcheck shell=bash
# 실험 실행 대상 추상화 (docs/infra/AWS_BENCH_LAB.md §4)
#
# 같은 실험 스크립트를 두 환경에서 돌린다. 실험 스크립트는 이 파일을 source해서 아래 함수만 쓴다.
#   BENCH_TARGET=local : 지금까지의 동작 (Windows Docker Desktop + Git Bash).
#                        DB·Kafka는 docker exec, 앱은 호스트 java -jar, k6는 docker run.
#   BENCH_TARGET=aws   : infra/aws/lab의 loadgen에서 실행.
#                        DB는 mysql -h, 다른 호스트는 ssh, k6·java는 loadgen에서 직접.
#
# BENCH_TARGET을 정하지 않으면 ~/lab/bench.env.aws(Terraform이 loadgen에 만든다)가 있을 때 aws, 없으면 local.
#
# 함수
#   bench_mysql <market|mp> [mysql 인자...]           root로 mysql client 실행 (stdin 전달)
#   bench_kafka <tool.sh> [인자...]                    Kafka 컨테이너의 /opt/kafka/bin 도구
#   bench_docker <호스트 역할> [docker 인자...]         그 호스트의 docker (local은 역할 무시)
#   bench_k6 <이름> <스크립트 dir> <출력 dir> <script.js> [k6 run 인자...]
#                                                     → <출력 dir>/k6.json. MARKET_URL·MP_URL은 대상에 맞게 넣는다
#   bench_poll <market|mp> <db> <sql> <timeout 초>     sql 결과가 1이 되는 시각(epoch ms, k6와 같은 시계) 또는 timeout
#   native_path <경로>                                 java·docker에 넘길 경로 (local: Windows 경로)
#   bench_record_env <파일>                            실행 환경(호스트 사양, MySQL 설정, 도구 버전) 기록
# 변수
#   BENCH_MARKET_URL / BENCH_MP_URL / BENCH_CONNECT_URL   스크립트(러너)에서 본 주소
#   K6_MARKET_URL / K6_MP_URL                             k6에서 본 주소

[ -n "${BENCH_TARGET_LOADED:-}" ] && return 0
BENCH_TARGET_LOADED=1

BENCH_ENV_FILE="${BENCH_ENV_FILE:-$HOME/lab/bench.env.aws}"
if [ "${BENCH_TARGET:-}" = aws ] || { [ -z "${BENCH_TARGET:-}" ] && [ -f "$BENCH_ENV_FILE" ]; }; then
  [ -f "$BENCH_ENV_FILE" ] || { echo "BENCH_TARGET=aws인데 $BENCH_ENV_FILE 이 없다" >&2; exit 1; }
  set -a
  # shellcheck disable=SC1090
  . "$BENCH_ENV_FILE"
  set +a
fi
BENCH_TARGET="${BENCH_TARGET:-local}"

case "$BENCH_TARGET" in
  local)
    BENCH_MARKET_URL="${BENCH_MARKET_URL:-http://localhost:8082}"
    BENCH_MP_URL="${BENCH_MP_URL:-http://localhost:8080}"
    BENCH_CONNECT_URL="${BENCH_CONNECT_URL:-http://localhost:18083}"
    K6_MARKET_URL="${K6_MARKET_URL:-http://host.docker.internal:8082}"
    K6_MP_URL="${K6_MP_URL:-http://host.docker.internal:8080}"
    ;;
  aws)
    BENCH_MARKET_URL="${BENCH_MARKET_URL:-${MARKET_URL:-http://market-service:8082}}"
    BENCH_MP_URL="${BENCH_MP_URL:-${MP_URL:-http://member-point-service:8080}}"
    BENCH_CONNECT_URL="${BENCH_CONNECT_URL:-${CONNECT_URL:-http://kafka-connect:8083}}"
    K6_MARKET_URL="${K6_MARKET_URL:-$BENCH_MARKET_URL}"
    K6_MP_URL="${K6_MP_URL:-$BENCH_MP_URL}"
    ;;
  *) echo "BENCH_TARGET은 local 또는 aws: $BENCH_TARGET" >&2; exit 1 ;;
esac
MARKET_MYSQL_ROOT_PASSWORD="${MARKET_MYSQL_ROOT_PASSWORD:-market-root-local-password}"
MEMBERPOINT_MYSQL_ROOT_PASSWORD="${MEMBERPOINT_MYSQL_ROOT_PASSWORD:-memberpoint-root-local-password}"
export BENCH_TARGET

# ssh 명령 문자열로 넘길 인자 따옴표 처리 (원격 셸이 같은 인자로 다시 나누게)
_bench_quote() {
  local a out=""
  for a in "$@"; do out+="$(printf '%q' "$a") "; done
  printf '%s' "$out"
}

_bench_ssh() { # _bench_ssh <host> <명령 문자열>
  ssh -o BatchMode=yes -o ConnectTimeout=10 "$1" "$2"
}

_bench_db() { # _bench_db <market|mp> → "container host password"
  case "$1" in
    market) echo "market-mysql ${MARKET_DB_HOST:-market-mysql} $MARKET_MYSQL_ROOT_PASSWORD" ;;
    mp)     echo "member-point-mysql ${MP_DB_HOST:-member-point-mysql} $MEMBERPOINT_MYSQL_ROOT_PASSWORD" ;;
    *) echo "bench: DB는 market 또는 mp: $1" >&2; return 2 ;;
  esac
}

bench_mysql() {
  local container host pw
  read -r container host pw <<< "$(_bench_db "$1")" || return 2
  shift
  if [ "$BENCH_TARGET" = aws ]; then
    MYSQL_PWD="$pw" mysql -h "$host" -uroot "$@"
  else
    MSYS_NO_PATHCONV=1 docker exec -i -e MYSQL_PWD="$pw" "$container" mysql -uroot "$@"
  fi
}

bench_kafka() {
  local tool="$1"; shift
  if [ "$BENCH_TARGET" = aws ]; then
    _bench_ssh "${KAFKA_HOST:-kafka}" "docker exec -i kafka /opt/kafka/bin/$tool $(_bench_quote "$@")"
  else
    MSYS_NO_PATHCONV=1 docker exec -i kafka "/opt/kafka/bin/$tool" "$@"
  fi
}

bench_docker() {
  local host="$1"; shift
  if [ "$BENCH_TARGET" = aws ]; then
    _bench_ssh "$host" "docker $(_bench_quote "$@")"
  else
    MSYS_NO_PATHCONV=1 docker "$@"
  fi
}

native_path() {
  if [ "$BENCH_TARGET" = local ] && command -v cygpath > /dev/null 2>&1; then cygpath -m "$1"; else printf '%s\n' "$1"; fi
}

bench_k6() {
  local name="$1" scripts="$2" out="$3" script="$4"; shift 4
  local urls=(-e "MARKET_URL=$K6_MARKET_URL" -e "MP_URL=$K6_MP_URL")
  if [ "$BENCH_TARGET" = aws ]; then
    k6 run --quiet --out "json=$out/k6.json" "${urls[@]}" "$@" "$scripts/$script"
  else
    MSYS_NO_PATHCONV=1 docker run --rm --name "$name" \
      -v "$(native_path "$scripts"):/scripts:ro" -v "$(native_path "$out"):/out" \
      grafana/k6:latest run --quiet --out json=/out/k6.json "${urls[@]}" "$@" "/scripts/$script"
  fi
}

# 완료 시각은 k6와 같은 시계로 잰다. local: DB 컨테이너 안(k6 컨테이너와 같은 Docker VM 시계).
# aws: loadgen에서 직접 (mysql 호출 1회 수 ms + 50ms 간격. 결과 해상도는 약 50~70ms).
bench_poll() {
  local which="$1" db="$2" sql="$3" timeout="$4" container host pw
  read -r container host pw <<< "$(_bench_db "$which")" || return 2
  if [ "$BENCH_TARGET" = aws ]; then
    local deadline=$(( $(date +%s) + timeout ))
    while [ "$(date +%s)" -lt "$deadline" ]; do
      if [ "$(bench_mysql "$which" -N "$db" -e "$sql" 2> /dev/null)" = "1" ]; then date +%s%3N; return 0; fi
      sleep 0.05
    done
    echo timeout
  else
    MSYS_NO_PATHCONV=1 docker exec -i -e MYSQL_PWD="$pw" "$container" sh -s <<EOF
deadline=\$((\$(date +%s) + $timeout))
while [ \$(date +%s) -lt \$deadline ]; do
  if [ "\$(mysql -uroot -N $db -e "$sql" 2>/dev/null)" = "1" ]; then date +%s%3N; exit 0; fi
  sleep 0.05
done
echo timeout
EOF
  fi
}

bench_record_env() { # bench_record_env <파일>
  local f="$1" h
  local root; root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
  local vars="SELECT VERSION(), @@innodb_flush_log_at_trx_commit, @@sync_binlog, @@innodb_redo_log_capacity, @@innodb_buffer_pool_size, @@binlog_format, @@gtid_mode"
  {
    echo "target=$BENCH_TARGET"
    echo "recorded_at=$(date '+%Y-%m-%dT%H:%M:%S%z')"
    echo "scripts_commit=$(git -C "$root" rev-parse --short=7 HEAD 2> /dev/null || echo n/a)"
    echo "mysql_vars=version,flush_log_at_trx_commit,sync_binlog,redo_capacity,buffer_pool,binlog_format,gtid_mode"
    echo "mysql_market=$(bench_mysql market -N -e "$vars" 2> /dev/null | tr '\t' ',')"
    echo "mysql_mp=$(bench_mysql mp -N -e "$vars" 2> /dev/null | tr '\t' ',')"
    if [ "$BENCH_TARGET" = aws ]; then
      echo "k6=$(k6 version 2> /dev/null | head -1)"
      echo "java_runner=$(java -version 2>&1 | head -1)"
      for h in loadgen db-market db-mp app-market app-mp kafka; do
        local cmd='t=$(curl -s -X PUT -H "X-aws-ec2-metadata-token-ttl-seconds: 60" http://169.254.169.254/latest/api/token); m() { curl -s -H "X-aws-ec2-metadata-token: $t" "http://169.254.169.254/latest/meta-data/$1"; }; printf "%s,%s,%s,%s cpu,clock offset %s" "$(m instance-type)" "$(m placement/availability-zone)" "$(m ami-id)" "$(nproc)" "$(chronyc tracking | grep "System time" | cut -d: -f2 | tr -s " " | cut -d" " -f2-4)"'
        if [ "$h" = loadgen ]; then echo "host_$h=$(bash -c "$cmd")"; else echo "host_$h=$(_bench_ssh "$h" "$cmd" 2> /dev/null)"; fi
      done
    else
      echo "host=$(uname -srm), $(getconf _NPROCESSORS_ONLN 2> /dev/null || echo '?') cpu"
      echo "docker=$(docker info --format '{{.OperatingSystem}}, {{.NCPU}} cpu, {{.MemTotal}} bytes' 2> /dev/null)"
      echo "k6_image=$(docker image inspect grafana/k6:latest --format '{{index .RepoDigests 0}}' 2> /dev/null)"
      echo "java_runner=$(java -version 2>&1 | head -1)"
    fi
  } > "$f"
}
