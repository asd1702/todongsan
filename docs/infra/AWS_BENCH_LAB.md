# 동네대전 Market — AWS 재측정 환경 구성안

작성 2026-12-15 · 기준 커밋 `cd2af47` (main HEAD)

## 0. 목표와 원칙

**목표** 로컬(Windows Docker Desktop)에서 잰 T3·T4 수치를, Terraform으로 띄운 AWS 환경에서 **before/after 모두** 다시 재서 비교가 환경과 무관하게 성립하는지 확인한다.

**원칙**

1. before와 after는 **같은 환경, 같은 시간대, 번갈아(ABAB)** 잰다. 로컬 before와 AWS after는 섞지 않는다.
2. 조건마다 **5회 이상** 반복하고 중앙값과 최소~최대를 보고한다.
3. 실험 스크립트는 **새로 만들지 않고 이식**한다. 같은 스크립트가 로컬과 AWS 양쪽에서 돌아야 한다.
4. 환경 차이는 숫자로 설명한다. COMMIT 지연과 네트워크 RTT를 로컬과 AWS 양쪽에서 같은 방법으로 잰다.
5. 쓸 때만 켠다. `apply` → 측정 → 결과를 S3로 보냄 → `destroy`.

## 1. 무엇을 재는가

### 1.1 before/after 정의 (레포 확인 결과)

대부분 **현재 코드(HEAD)의 런타임 플래그**로 before를 재현할 수 있다. 기능을 끄는 플래그를 롤백·비교용으로 남겨 둔 덕분이다. 1만 명 정산만 옛 커밋이 필요하다.

| 실험 | before | after | 근거 |
|---|---|---|---|
| T3-a 정산 중 사용자 간섭 | HEAD, `MARKET_POINT_TRANSPORT_MODE=sync` | HEAD, `async` + `member_id` | `apps.sh start sync\|async` |
| T3-b 1만 명 정산 시간 | **커밋 `85a05c7`** (MP 배치화 `aebaf0e` 직전) | HEAD | 결과 ⑨ 109초 = 배치화 전. 끄는 플래그 없음 |
| T4-a 인기 마켓 몰림 | HEAD, 입장 한도 `0/0`, 묶음 끔 | HEAD 기본값 (16/24, 묶음 켬) | 결과 ⑲ run1, ㉒, ㉕ |
| T4-b 인기 마켓 처리량 | HEAD, 묶음 끔 + 8/16 | HEAD, 묶음 켬 + 16/24 | 결과 ㉕ 19.6 → 37.8/s |
| T4-c MP 정지 후 회복 | HEAD, 서킷 끔 + readTimeout 5초 | HEAD, 서킷 켬 + 2초 | 결과 ⑳ A vs B, `sweep-cb.sh`. 둘 다 입장 한도·묶음을 꺼서(`SWEEP_EXTRA_ARGS`) ⑳ 당시 조건과 맞춘다 |
| T4-d 확정 TX 시간 분해 | — | HEAD, 10/s · 25/s | 결과 ㉔ commit 55~63%. **환경 차이 설명용** |

- `85a05c7`과 HEAD 사이에 Flyway 마이그레이션 변경은 없다(`git diff --stat`으로 확인). 같은 DB 스키마로 두 버전을 모두 돌릴 수 있다. 계약 스키마는 v2(chunk)만 추가됐고 기본값이 item(v1)이라 영향이 없다.
- 확인용: T4-a before를 플래그로 재현한 값이 원래 코드와 같은지 **커밋 `e6d1505`로 1회 교차 확인**한다.
- `85a05c7` 당시 redo log는 100MB였다(2GB 변경 `18d91e4`는 그 뒤). AWS에서는 **두 버전 모두 2GB**로 맞추고, 문서에 이 차이를 밝힌다.

### 1.2 다시 재지 않는 것

| 실험 | 처리 | 이유 |
|---|---|---|
| T1 대사·펜싱 | AWS에서 `fault.sh` 시나리오 1회씩, verify PASS만 확인 | 정합성 결과는 환경과 무관 |
| T2 데드락 | 생략. 여유가 있으면 `b992164^` vs `b992164` 1회 | 잠금 순서 문제라 어디서든 재현. 원래 실험이 tmpfs DB와 JVM 내부 부하라 AWS로 옮길 이유가 약함 |
| T3 장애 주입 (DB 150초, MP DB, Connect 정지) | 각 1회, verify PASS 확인 | 정합성 확인용 |

### 1.3 실행 매트릭스

| ID | 스크립트 | 조건 | 반복 | 대략 소요 |
|---|---|---|---|---|
| T3-a | `settlement/suite.sh` | N=1,000, spend 50 rps, sync / async | 각 5회 + warmup | 40분 |
| T3-b | `settlement/run.sh` | N=10,000, `85a05c7` / HEAD 번갈아 | 각 5회 + warmup(N=1,000, 버림. 로컬 ⑨와 같음) | 1.5시간 (before 1회 약 2분 이상) |
| T4-a | `resilience/sweep-admission.sh` 변형 | 인기 50/s + 다른 마켓 5/s + 조회 10/s | 각 5회 | 40분 |
| T4-b | `resilience/sweep-batch.sh` | 인기 100/s, off·8/16 / on·16/24 | 각 5회 | 40분 |
| T4-c | `resilience/sweep-cb.sh` | 25/s, MP 30초 정지, A / B | 각 5회 | 40분 |
| T4-d | `resilience/confirm-breakdown.sh` | 10/s, 25/s | 각 3회 | 20분 |
| ENV | (새로 추가) `env-probe.sh` | fsync 지연, 단건 COMMIT 지연, 호스트 간 RTT | 로컬·AWS 각 1회 | 10분 |

- 로컬 결과 메모에 따르면 **재기동 뒤 첫 run이 느리다**(결과 ⑱). 설정을 바꿀 때마다 warmup run을 1회 돌리고 결과에서 뺀다.
- 정순 → 역순으로 돌리는 기존 sweep 방식(`0 2 4 8 16 16 8 4 2 0`)을 그대로 쓴다.

## 2. 토폴로지

```text
                         ap-northeast-2a (단일 AZ, cluster placement group)
 ┌─────────────────────────────────────────────────────────────────────────────┐
 │ VPC 10.40.0.0/16 · public subnet 10.40.1.0/24 · 인바운드는 SG 내부끼리만      │
 │                                                                             │
 │  ┌──────────┐  HTTP   ┌──────────────┐  JDBC  ┌────────────────┐            │
 │  │ loadgen  │───────▶│ app-market   │───────▶│ db-market      │            │
 │  │ k6       │        │ market-svc   │        │ MySQL 8.4      │──┐         │
 │  │ 러너     │  HTTP   │              │ Feign  └────────────────┘  │ binlog  │
 │  │ mysql cli│───────▶│ app-mp       │◀──────(spend)              │         │
 │  │ JDK 21   │        │ member-point │  JDBC  ┌────────────────┐  │         │
 │  └────┬─────┘        └──────┬───────┘───────▶│ db-mp          │──┤         │
 │       │ SQL: 시드·폴러·장애 주입 │ Kafka        │ MySQL 8.4      │  │         │
 │       └──────────────────────┼─────────────── └────────────────┘  │         │
 │                       ┌──────▼──────────────────────────┐         │         │
 │                       │ kafka: Kafka 3.9.1 (KRaft, 파티션 3)│◀────────┘         │
 │                       │        Debezium Connect 3.0       │  CDC              │
 │                       └──────────────────────────────────┘                   │
 └───────────────┬─────────────────────────────────────────────────────────────┘
                 │ S3 gateway endpoint (무료)          접속: SSM Session Manager
                 ▼
          s3://<results-bucket>  (별도 스택이라 destroy해도 남음)
```

### 2.1 호스트

| 역할 | 타입 | 디스크 | 올라가는 것 |
|---|---|---|---|
| `db-market` | m7i.large (2 vCPU, 8GB) | gp3 50GB, 3000 IOPS / 125MB/s | `market-mysql` 컨테이너 |
| `db-mp` | m7i.large | gp3 50GB, 3000 IOPS / 125MB/s | `member-point-mysql` 컨테이너 |
| `app-market` | m7i.xlarge (4 vCPU, 16GB) | gp3 20GB | `market-service` 컨테이너 |
| `app-mp` | m7i.xlarge | gp3 20GB | `member-point-service` 컨테이너 |
| `kafka` | m7i.large | gp3 30GB | Kafka + Kafka Connect(Debezium) |
| `loadgen` | m7i.large | gp3 30GB | k6, 실험 스크립트, mysql client, JDK 21(Analyze.java), awscli |

**이 구성으로 고른 이유**

- **DB와 앱을 분리하고, 두 DB도 나눈다.** 한 호스트에 모으면 로컬과 별 차이가 없다. 서비스별 DB 분리를 물리적으로도 지켜서, MP 지급 COMMIT과 Market 결과 반영 COMMIT이 같은 디스크를 두고 다투지 않게 한다.
- **버스트형(t3/t4g)은 쓰지 않는다.** CPU 크레딧이 떨어지면 측정 도중 성능이 꺾인다.
- **x86(m7i)을 쓴다.** Graviton이 더 싸지만 Debezium Connect 이미지의 arm64 지원을 확인하지 않았다. 확인되면 m7g로 바꿔도 된다.
- **부하기(loadgen)를 분리한다.** 로컬에서는 k6가 서버와 같은 머신의 CPU를 나눠 썼다.
- **RDS와 MSK는 쓰지 않는다.** 기존 장애 주입(계정 잠금, `KILL`, 트리거, `FLUSH TABLES WITH READ LOCK`)을 그대로 쓰려면 root 권한이 필요하다. RDS에서는 `FLUSH TABLES WITH READ LOCK`이 막혀 있어 T4-c를 바꿔야 한다. MSK는 비용이 크다. 문서에는 "EC2 위 자체 운영 MySQL·Kafka"라고 밝힌다.
- **cluster placement group을 쓴다.** 무료이고 호스트 간 RTT를 줄이고 고르게 만든다.

## 3. 고정할 설정

측정 결과에 영향을 주는 값을 모두 Terraform 변수나 compose 파일에 고정하고, run마다 `env.json`으로 남긴다.

| 범주 | 값 | 비고 |
|---|---|---|
| MySQL | `mysql:8.4`, `innodb_flush_log_at_trx_commit=1`, `sync_binlog=1`, `innodb_redo_log_capacity=2G`, binlog ROW·GTID | `infra/docker-compose.yml`과 같게 |
| MySQL 버퍼 풀 | 로컬과 같게 기본값(128MB) 유지 | 키우면 디스크 차이와 메모리 차이가 섞인다. 바꾸고 싶으면 별도 조건으로 |
| JVM | Temurin 21 JRE 이미지(`Dockerfile.lab`), `JAVA_OPTS=-Xms2g -Xmx2g`, GC 기본(G1) | 레포 Dockerfile은 JRE 17이라 쓰지 않는다. 로컬은 힙 기본값이었다. 양쪽 값을 기록 |
| Hikari | 앱 기본 10, MP consumer 전용 풀은 `application.yml` 값 | 변경 금지 |
| Kafka | 3.9.1, 파티션 3, RF 1, listener 동시성 3 | 로컬과 같게 |
| 앱 플래그 | 실험별로 `MARKET_APP_ARGS`·`MP_APP_ARGS`로만 바꿈 | `apps.sh`와 같은 방식 |
| 시각 | 모든 호스트 chrony(Amazon Time Sync `169.254.169.123`), TZ Asia/Seoul | §4.3 참고 |

**환경 측정(ENV, 로컬·AWS 양쪽)**

- `fio --fsync=1 --bs=4k --rw=write` 단일 스레드: fsync 지연 p50/p99
- 단건 `INSERT + COMMIT` 1,000회 평균 (mysqlslap 또는 짧은 SQL 루프)
- 호스트 간 RTT: `loadgen → app`, `app → db` (`ping`, `mysql -e 'SELECT 1'` 1,000회)

이 세 값이 있으면 "로컬 COMMIT 13~20ms → AWS ?ms, 왕복 ?ms 추가"로 수치가 바뀐 이유를 한 줄에 설명할 수 있다. ㉔에서 확정 TX의 29~36%가 왕복·앱 시간이었으니, AWS에서는 **commit은 줄고 왕복은 늘 가능성**이 있다.

## 4. 스크립트 이식

구현됨: [`scripts/bench/lib/target.sh`](../../scripts/bench/lib/target.sh). 실험 스크립트는 이 파일을 `source`하고 아래 함수만 쓴다. `BENCH_TARGET`을 정하지 않으면 `~/lab/bench.env.aws`(Terraform이 loadgen에 만든다)가 있을 때 `aws`, 없으면 `local`이다. **local 동작은 바꾸지 않았다.**

### 4.1 바꾼 지점

| 위치 | local (기존 그대로) | aws | 함수 |
|---|---|---|---|
| `mq`·`mpq`·`pq`·`mysql_q` (9개 스크립트) | `docker exec <container> mysql -uroot` | loadgen에서 `mysql -h market-mysql -uroot` | `bench_mysql <market\|mp>` |
| `run.sh` 완료 폴러 | DB 컨테이너 안 셸 루프 (Docker VM 시계) | loadgen에서 mysql 루프 (k6와 같은 시계) | `bench_poll` |
| `apps.sh` start/stop/status | 호스트 `java -jar`, `netstat`, `taskkill` | 앱 호스트에 ECR 이미지 `docker run --network host` (ssh) | `apps.sh` 안 `aws_start`·`aws_stop` |
| `apps.sh` 로그·준비 판정 | 로컬 로그 파일 grep | `ssh … docker logs -f`를 같은 로그 파일로 받아 같은 grep | `follow_log` |
| k6 | `docker run grafana/k6`, `host.docker.internal` | loadgen의 k6 바이너리, 사설 이름 | `bench_k6` |
| 톰캣·Hikari 지표 샘플러 | `curl localhost:8082` | `curl market-service:8082` | `$BENCH_MARKET_URL` |
| Kafka 도구 (`sweep*.sh`, `health.sh`, `replay-dlt.sh`) | `docker exec kafka /opt/kafka/bin/…` | `ssh kafka docker exec …` (인자 따옴표 보존) | `bench_kafka` |
| Connect 재시작·REST | `docker restart kafka-connect`, `localhost:18083` | `ssh kafka docker …`, `kafka-connect:8083` | `bench_docker`, `$BENCH_CONNECT_URL` |
| `Analyze.java`·`StallAnalyze.java` | `java "$(cygpath -m …)"` | `java …` | `native_path` |

추가한 것:

- `apps.sh`: `BENCH_APP_VERSION=<sha>`로 띄울 이미지 버전을 고른다(기본: 스크립트 저장소 HEAD). `apps.state`에 `TARGET`·`VERSION`을 남기고, `build`는 aws에서 ECR 이미지가 있는지만 확인한다.
- `apps.sh`: MP readiness가 404면(워밍업이 생기기 전 버전, 예: `85a05c7`) `/actuator/health` UP으로 대신한다.
- `fault.sh connect-stop <run> <sec>`: 정산이 시작되면 Kafka Connect를 sec초 멈춘다 (T3 장애 3종 중 스크립트가 없던 것).
- `env-probe.sh`: fsync, 서버 기준 COMMIT, 왕복 시간을 local과 aws에서 같은 방법으로 잰다 (§3).
- 실행 환경 기록: `apps.sh start`가 `reports/bench/settlement/env.txt`를 만든다. 호스트 타입·AZ·AMI·vCPU·시계 오차, MySQL 설정, 도구 버전이 들어간다. 정산 run 디렉터리와 `spend-stall`·`multi-market` 결과에 함께 남는다.
- 스크립트 실행 권한: 스크립트끼리 직접 실행하므로 `scripts/bench`, `scripts/cdc`의 `.sh`를 100755로 바꿨다. loadgen 부팅 스크립트도 clone한 뒤 실행 권한을 준다.

이식하지 않은 것: `run-deadlock-repro.sh`, `run-prediction-bench.sh`(테스트 JVM 안 부하, tmpfs DB), `trace-mysql.sh`, `capture-natural.ps1`, `scripts/resilience/*.ps1`. 이번 AWS 측정 범위 밖이다.

### 4.2 검증 (2026-12-15, AWS 실제 apply 전)

`ssh`·`docker`·`mysql`·`k6`·`java`·`curl`·`aws`를 호출 기록용 가짜 명령으로 바꿔 끼운 하네스에서 실행했다.

| 대상 | 확인한 것 |
|---|---|
| `target.sh` | ssh를 거친 인자 보존 (탭, 공백, `&`, `!!`, `$`, 따옴표), 폴러가 3번째 조회에서 완료 시각 반환 |
| `apps.sh` (aws) | 이미지 확인 성공·실패, 전체·MP만 재기동, 구버전 readiness 404 → health, status, stop, `MARKET_APP_ARGS` 전달 |
| `run.sh` (aws) | health → 시드 → 락 지표 → 폴러 2개 → k6 → verify → Analyze → `results.csv` 한 줄까지 |
| `run.sh` (local) | 기존과 같은 `docker exec`·컨테이너 안 폴러·`docker run k6` 경로, ssh 호출 0 |
| `spend-stall.sh`, `multi-market.sh` | k6 인자, 지표 샘플러 주소, MP 쓰기 차단(`FLUSH TABLES WITH READ LOCK`)이 네트워크로 나감 |
| `fault.sh connect-stop`·`clear`, `health.sh`, `env-probe.sh` | 대상 호스트의 docker·Kafka 도구 호출, 결과 파싱 |

남은 확인: 실제 MySQL·Kafka·앱과의 동작, Windows Git Bash에서 local 모드 회귀(`apps.sh`의 local 경로는 함수로 옮기기만 했다). 첫 apply에서 §6 순서대로 확인한다.

### 4.3 시각 기준

`run.sh`와 `stage-breakdown.sh`는 k6 시각과 DB 폴러 시각을 같은 시계로 비교한다(로컬에서는 둘 다 Docker VM 시계). AWS에서는 **폴러를 loadgen으로 옮겨** k6와 같은 시계를 쓴다. 폴링 간격 50ms에 mysql 호출 수 ms가 더해져 완료 시각 해상도는 약 50~70ms다(1만 명 정산 수 초 대비 무시할 수준). outbox `created_at`(DB 호스트 시계)을 쓰는 `stage-breakdown.sh`만 호스트 간 시계 오차의 영향을 받는다. chrony 오차를 `env.txt`에 남긴다.

### 4.4 버전별 이미지

- loadgen에서 `~/lab/build-images.sh main 85a05c7 e6d1505`: 커밋마다 `git worktree` → `bootJar` → Temurin 21 이미지 → ECR `todongsan-bench/<svc>:<sha>`.
- 실험할 때 `BENCH_APP_VERSION=85a05c7 scripts/bench/settlement/apps.sh start async member_id`처럼 버전을 고른다. 실험 스크립트 자체는 항상 HEAD(브랜치) 것을 쓴다.

## 5. Terraform 구조

구현됨: [`infra/aws/`](../../infra/aws/README.md). state는 두 스택 모두 로컬 파일이다 (1인 실험이라 원격 state·잠금은 생략).

```text
infra/aws/
├─ bootstrap/                 # 한 번만 apply, destroy하지 않음
│  ├─ main.tf                 #   결과 S3 버킷(버전 관리·공개 차단), ECR 2개, AWS Budgets(메일 있을 때)
│  ├─ variables.tf  outputs.tf  terraform.tfvars.example
└─ lab/                       # 측정할 때마다 apply → destroy
   ├─ versions.tf             #   provider, bootstrap 로컬 state 참조
   ├─ variables.tf            #   인스턴스 타입 map(t* 거부), DB 볼륨, AMI, repo_ref, 자동 종료, 이미지 태그
   ├─ locals.tf               #   호스트 6대 정의, 고정 사설 IP, /etc/hosts 블록, bench.env.aws
   ├─ network.tf              #   VPC, public subnet, IGW, S3 gateway endpoint, SG, placement group
   ├─ iam.tf                  #   node(SSM+ECR pull) / loadgen(SSM+ECR push+결과 버킷 쓰기)
   ├─ secrets.tf              #   DB 비밀번호(random), 내부 SSH 키(tls)
   ├─ instances.tf            #   for_each 호스트, user_data(gzip), gp3, IMDSv2, stop on shutdown
   ├─ outputs.tf              #   호스트 목록, SSM 접속 명령, bench_env(sensitive)
   ├─ templates/              #   common · db · app · kafka · loadgen 부팅 스크립트
   ├─ files/                  #   loadgen ~/lab/: build-images.sh, Dockerfile.lab(Temurin 21),
   │                          #   register-connectors.sh, check.sh
   └─ tests/plan.tftest.hcl   #   mock provider로 자격 증명 없이 plan 검증 (4개)
```

**설계 포인트**

- **서비스 이름을 그대로 쓴다.** user_data가 모든 호스트의 `/etc/hosts`에 `market-mysql`, `member-point-mysql`, `kafka`, `kafka-connect`, `market-service`, `member-point-service`를 고정 사설 IP로 적는다. 컨테이너는 `--network host`로 띄워 같은 이름 해석과 NAT 없는 경로를 쓴다. 기존 설정(`DB_HOST=market-mysql`, `kafka:29092`, 커넥터 JSON)을 고치지 않아도 된다. 비밀번호만 바꿔 넣는다.
- **사설 IP를 고정한다.** 인스턴스끼리 IP를 참조하면 user_data에 의존 순환이 생긴다. `cidrhost`로 미리 정해서 한 번에 렌더링한다.
- **실험용 이미지는 Temurin 21이다.** 로컬 실험은 호스트 Temurin 21로 `java -jar`를 돌렸는데, 레포 Dockerfile은 JRE 17이다. 런타임을 맞추려고 `Dockerfile.lab`을 따로 둔다.
- **SSH 포트를 열지 않는다.** 내 PC에서는 SSM Session Manager로 loadgen에 들어간다. 호스트 간 제어는 SG 내부 SSH(Terraform이 만든 키)로 한다.
- **결과는 별도 스택에 둔다.** `lab`을 `destroy`해도 S3 결과와 ECR 이미지는 남는다.
- **안전장치**: 모든 인스턴스에 `shutdown -h +${auto_shutdown_minutes}`(기본 480분)와 `instance_initiated_shutdown_behavior = "stop"`을 건다. 잊고 자도 8시간 뒤 꺼진다. Budgets 알림은 bootstrap에 둔다.
- **NAT Gateway는 쓰지 않는다.** 시간당 비용이 들고, public subnet + 외부 인바운드 0 + 공인 IP로 충분하다.

## 6. 실행 절차

```text
묶음 러너 [`infra/aws/lab/files/phase.sh`](../../infra/aws/lab/files/phase.sh)가 아래 명령을 묶음(t3a·t3b·fault·t4a·t4b·t4a2·t4c·t4d)으로 돌리고, verify FAIL이면 멈춘다. 2026-12-15 실행 기록은 결과 문서 §7.

0. (최초 1회) bootstrap apply → ECR·S3·Budgets
1. lab apply (약 5분, 부팅 스크립트 3~5분 더) → loadgen에 ~/lab/bench.env.aws
2. SSM으로 loadgen 접속 → ~/lab/check.sh: 두 DB 설정값, Connect, 시계, 도구 버전
3. 이미지 빌드·푸시: ~/lab/build-images.sh <스크립트 브랜치> 85a05c7 e6d1505
4. 앱 1회 기동(Flyway) → ~/lab/register-connectors.sh → scripts/cdc/health.sh
5. ENV 측정: apps.sh stop → scripts/bench/env-probe.sh
6. seed members (15,000명) → T3-a → T3-b → 장애 주입 3종
7. T4-a → T4-b → T4-c → T4-d (교차 확인 e6d1505 1회)
8. 실험 묶음마다 aws s3 sync reports/ s3://<bucket>/<날짜>/
9. lab destroy
```

loadgen은 GitHub에서 `repo_ref`(기본 `main`)를 받는다. 이 브랜치가 main에 들어가기 전이면 브랜치를 push하고 `repo_ref = "feature/aws-bench-lab"`으로 apply한다.

loadgen에서의 명령 (저장소 루트 `~/todongsan`, `BENCH_TARGET`은 자동으로 aws):

```bash
S=scripts/bench/settlement; R=scripts/bench/resilience
AFTER=$(git rev-parse --short=7 HEAD)          # apps.sh 기본 버전과 같다

# 4. 앱 1회 기동 → 커넥터 등록 → 파이프라인 점검
$S/apps.sh build && $S/apps.sh start async member_id
~/lab/register-connectors.sh && scripts/cdc/health.sh

# 5. 환경 측정 (앱을 멈추고)
$S/apps.sh stop && scripts/bench/env-probe.sh

# 6. T3-a: sync / async, N=1,000, 5라운드 (warmup 포함 run 12개)
$S/seed.sh members
BENCH_CONFIGS="sync na;async member_id" $S/suite.sh 5 50 1000

# 6. T3-b: 1만 명, before(85a05c7) / after 번갈아 5회씩. run마다 cleanup으로 run 번호 대역을 비운다
for i in 1 2 3 4 5; do
  for v in 85a05c7 "$AFTER"; do
    BENCH_APP_VERSION=$v $S/apps.sh start async member_id > /dev/null
    $S/cleanup.sh run 1 > /dev/null; $S/run.sh 1 1000 50 "warmup-$v" > /dev/null    # 재기동 직후 1회는 버린다 (로컬 ⑨와 같이 N=1,000)
    $S/cleanup.sh run 2 > /dev/null; BENCH_POLL_TIMEOUT_SEC=900 $S/run.sh 2 10000 50 "t3b-$v-r$i" | tail -1
  done
done

# 6. 장애 주입 (N=1,000, 각 1회). 다른 터미널에서 run.sh를 띄운 뒤 주입한다
$S/fault.sh outage 3 150 ; $S/fault.sh outage-mp 4 60 ; $S/fault.sh connect-stop 5 60 ; $S/fault.sh clear

# 7. T4 (설정 형식 label:묶음:묶음크기:마켓별 한도:전체 한도. before/after를 번갈아 5회씩)
OFF="--market.prediction.admission.max-in-flight-per-market=0 --market.prediction.admission.max-in-flight-total=0 --market.prediction.batch-confirm.enabled=false"
#   T4-a 몰림 보호: 인기 50/s + 다른 마켓 5/s + 조회 10/s. before = 한도·묶음 없음(⑲ run1), after = 기본값
SWEEP_BATCH_CONFIGS="$(for i in 1 2 3 4 5; do printf 'before:false:50:0:0 after:true:50:16:24 '; done)" $R/sweep-batch.sh 201
#   T4-b 인기 마켓 처리량: 100/s. before = 묶음 끔 + 8/16(㉕ 이전 기본), after = 묶음 켬 + 16/24
SWEEP_RATE=100 SWEEP_BATCH_CONFIGS="$(for i in 1 2 3 4 5; do printf 'off816:false:50:8:16 on1624:true:50:16:24 '; done)" $R/sweep-batch.sh 301
#   T4-c MP 30초 정지: 서킷 끔·5초 / 켬·2초. 입장 한도·묶음은 꺼서 ⑳(커밋 0691c1a)과 같은 조건으로
SWEEP_EXTRA_ARGS="$OFF" SWEEP_CB_CONFIGS="$(for i in 1 2 3 4 5; do printf 'A-off-5s:false:5000:25 B-on-2s:true:2000:25 '; done)" $R/sweep-cb.sh 401
#   T4-d 확정 트랜잭션 시간 분해 (환경 차이 설명용, ㉔ 9fd91d2와 같은 조건: 묶음 없음, 입장 한도 8/16)
ONLY_MARKET=1 MARKET_APP_ARGS="--management.endpoints.web.exposure.include=health,metrics --server.tomcat.mbeanregistry.enabled=true --market.prediction.batch-confirm.enabled=false --market.prediction.admission.max-in-flight-per-market=8 --market.prediction.admission.max-in-flight-total=16" $S/apps.sh start async member_id
for i in 1 2 3; do $R/confirm-breakdown.sh $((500 + i)) 10; $R/confirm-breakdown.sh $((510 + i)) 25; done

# 8. 결과 올리기
. ~/lab/bench.env.aws && aws s3 sync reports/bench "s3://$RESULTS_BUCKET/$(date +%F)/"
```

- T3-b에서 run 번호를 1·2로 재사용하는 이유: `ids.sh`의 run 대역은 40개라 1만 명 run을 그대로 쌓으면 금방 넘친다. 결과는 run 디렉터리와 `results.csv`의 label(`t3b-<버전>-r<회차>`)로 구분한다.
- 하루에 다 하려 하지 말고 **1일차 T3, 2일차 T4**처럼 나눈다. 매번 apply/destroy해도 5~10분이면 된다.
- 첫 apply에서는 **본측정 전에 T4-d 1회와 T3-a 1회만 돌려서** 로컬과 크게 다른 점이 있는지 먼저 본다. 예를 들어 commit 비중이 확 줄었다면 T4-b의 기대치를 미리 바꿔 두어야 한다.

## 7. 비용·시간 추정 (서울 온디맨드, 대략)

| 항목 | 계산 | 금액 |
|---|---|---|
| EC2 | xlarge 2대 × 약 $0.25 + large 4대 × 약 $0.125 ≈ 시간당 $1.0 × 20시간 | 약 $20 |
| EBS gp3 | 200GB, 켜 둔 시간만큼 일할 | $1 미만 |
| 공인 IPv4 | 6개 × $0.005 × 20시간 | $1 미만 |
| ECR·S3 | 이미지 몇 GB, 결과 수백 MB | $1 미만 |
| **합계** | 디버깅 포함 20~30시간 기준 | **약 $25~35** |

단가는 대략적인 값이다. apply 전에 `infracost`로 확인하거나 콘솔 요금표로 확인한다.

## 8. 포폴 반영 방식

측정 결과: **[AWS_BENCH_RESULTS.md](AWS_BENCH_RESULTS.md)** (2026-12-15). 주요 성과 표는 이렇게 바꾼다.

| 지표 | 로컬 (Docker Desktop) | AWS (EC2, 5회 중앙값) | 무엇이 바뀌었나 |
|---|---|---|---|
| 1만 명 정산 완료 | 109.7초 → 4.4초 | 23.1초 → 4.3초 (5.4배) | after는 같고 before가 달라짐: before는 지급 1건마다 COMMIT해서, COMMIT이 2.1배 비싼 로컬에서 더 느렸다 |
| 정산 중 다른 사용자 차감 p95 | 3.5초 → 55ms | 529ms → 15ms (약 35배) | sync의 절대 지연이 1/7로 줄어 배수가 작아짐 |
| 몰림 시 조회 p95 | 30초 → 13ms (50/s) | 8.9초 → 2ms (300/s) | 마켓 한계가 27/s → 170/s라 부하를 한계의 약 2배로 맞춤 |
| 인기 마켓 처리량 | 19.6 → 37.8건/s (1.93배) | 153.7 → 294.8건/s (1.92배) | 잠금 시간 중 COMMIT 비중이 같아(53~63%) 배수가 같음 |

실험 환경 표에 다음을 추가한다: 호스트 구성(6대, 타입), COMMIT 지연과 RTT(로컬 vs AWS), 반복 횟수, "Terraform으로 구성, 측정 후 삭제". **"실배포"나 "운영"이라고 쓰지 않는다.**

회고의 아쉬운 점 중 "로컬 환경", "반복 부족"은 이 작업의 결과로 고쳐 쓴다. 수치가 왜 달라졌는지는 결과 문서 §5에 있다.

## 9. 위험과 미결정

| 항목 | 내용 | 대응 |
|---|---|---|
| 개선 폭 축소 | COMMIT이 빨라지면 before도 빨라진다 (특히 T3-b, T4-b) | 그대로 보고하고 ENV 측정으로 설명. 원인 분석이 오히려 소재 |
| `85a05c7` + HEAD 스크립트 호환 | 스크립트는 HEAD를 쓰고 앱만 옛 버전. 토픽·API 이름은 같을 것으로 보이나 미확인 | 첫 apply에서 N=1,000으로 1회 확인 |
| 정산 준비 단계 흔들림 | 로컬에서도 원인 미상 (⑯, ⑱) | run마다 구간 분해(`stage-breakdown.sh`)를 남겨 재현되는지 확인 |
| 로컬 하드웨어 사양 미기록 | 비교 표에 필요 | 로컬 CPU·RAM·디스크, Docker Desktop 할당값 기록 |
| Debezium arm64 | Graviton 전환 시 | 지금은 x86으로 회피 |
| 단일 인스턴스 한계 | 입장 한도·서킷은 인스턴스마다 동작 | 이번 범위 밖. 회고에 그대로 둔다 |
