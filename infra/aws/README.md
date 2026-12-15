# AWS 측정 환경 (Terraform)

로컬(Windows Docker Desktop)에서 잰 정산·인기 마켓 실험을 AWS에서 다시 재기 위한 환경이다.
설계 배경과 실험 매트릭스: [`docs/infra/AWS_BENCH_LAB.md`](../../docs/infra/AWS_BENCH_LAB.md)

```text
bootstrap/  한 번만 만들고 지우지 않는다: 결과 S3 버킷, ECR 2개, 예산 알림
lab/        측정할 때마다 apply → destroy: VPC, EC2 6대, IAM, 부팅 스크립트
```

| 호스트 | 기본 타입 | 사설 IP | 별칭 (기존 설정 이름) | 부팅 시 하는 일 |
|---|---|---|---|---|
| db-market | m7i.large, gp3 3000 IOPS | 10.40.1.11 | market-mysql | MySQL 8.4 (server-id 2, redo 2GB, binlog ROW·GTID) |
| db-mp | m7i.large, gp3 3000 IOPS | 10.40.1.12 | member-point-mysql | MySQL 8.4 (server-id 1) |
| app-market | m7i.xlarge | 10.40.1.21 | market-service | Docker + ECR 인증. 앱은 실험 스크립트가 띄운다 |
| app-mp | m7i.xlarge | 10.40.1.22 | member-point-service | 위와 같음 |
| kafka | m7i.large | 10.40.1.31 | kafka-connect | Kafka 3.9.1 (KRaft, 파티션 3) + Debezium Connect 3.0 |
| loadgen | m7i.large | 10.40.1.41 | — | k6, MySQL client, JDK 17·21, 저장소, `~/lab/*` |

- 모든 컨테이너는 `--network host`로 띄운다. Docker 포트 포워딩(NAT)이 측정에 끼지 않게 하기 위해서다.
- 모든 호스트의 `/etc/hosts`에 위 별칭이 들어간다. 그래서 `DB_HOST=market-mysql`, `kafka:29092` 같은 기존 설정을 그대로 쓸 수 있다.
- 외부 인바운드는 없다. 내 PC에서는 SSM Session Manager로 loadgen에 들어가고, loadgen에서 다른 호스트로는 내부 SSH로 접근한다.

## 준비

- AWS 자격 증명 (`aws configure` 또는 `aws login`)
- [Session Manager plugin](https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-working-with-install-plugin.html)
- Terraform 1.6 이상 (작성·검증은 1.17.3, AWS provider 6.75)

## 1. bootstrap (최초 1회)

```bash
cd infra/aws/bootstrap
cp terraform.tfvars.example terraform.tfvars   # budget_email 입력 (커밋하지 않음)
terraform init
terraform apply
```

## 2. lab 띄우기

```bash
cd infra/aws/lab
terraform init
terraform test      # 자격 증명 없이 plan 검증 (mock provider)
terraform apply     # 생성 약 3~5분, 이어서 부팅 스크립트 3~5분
```

인스턴스 타입이나 placement group은 `terraform.tfvars`로 바꾼다. 예를 들어 cluster placement group에서 `InsufficientInstanceCapacity`가 나면 다음처럼 끈다.

```hcl
use_placement_group = false
```

## 3. loadgen에서 점검

```bash
$(terraform output -raw connect_loadgen)
```

접속한 뒤에는 다음을 실행한다.

```bash
sudo -iu ec2-user
cloud-init status --wait        # 부팅 스크립트 완료 대기 (로그: /var/log/lab-user-data.log)
~/lab/check.sh                  # 호스트·MySQL 설정값·Connect·시계 오차·도구 버전
```

## 4. 앱 이미지 빌드

```bash
~/lab/build-images.sh main 85a05c7 e6d1505
```

- 커밋마다 bootJar를 빌드해서 **Temurin 21 JRE** 이미지(`~/lab/Dockerfile.lab`)로 ECR에 올린다. 로컬 실험과 같은 런타임이다. 레포 Dockerfile은 JRE 17이라 쓰지 않는다.
- 태그는 커밋 sha다. 이미 올라간 sha는 건너뛴다.
- `85a05c7`은 1만 명 정산 before(MP 배치화 직전), `e6d1505`은 인기 마켓 before 교차 확인용이다.

## 5. 앱 기동·커넥터 등록·실험

```bash
cd ~/todongsan
scripts/bench/settlement/apps.sh start async member_id   # 첫 기동에서 Flyway가 outbox 테이블을 만든다
~/lab/register-connectors.sh
scripts/cdc/health.sh
```

실험 스크립트는 `~/lab/bench.env.aws`를 보고 자동으로 AWS 모드(`BENCH_TARGET=aws`)로 돈다. 띄울 앱 버전은 `BENCH_APP_VERSION=<sha>`로 고른다. 실험 순서와 명령은 [`docs/infra/AWS_BENCH_LAB.md`](../../docs/infra/AWS_BENCH_LAB.md) §6에 있다.

## 6. 결과 올리고 내리기

```bash
. ~/lab/bench.env.aws
aws s3 sync ~/todongsan/reports "s3://$RESULTS_BUCKET/$(date +%F)/"
```

S3에 올렸으면 loadgen에서 나와 내 PC에서 lab을 지운다.

```bash
terraform destroy
```

## 안전장치와 주의

- **자동 종료**: 모든 인스턴스가 부팅 후 480분(`auto_shutdown_minutes`)이 지나면 **stop**된다.
  - 연장: 해당 호스트에서 `sudo shutdown -c && sudo shutdown -h +120`
  - stop된 인스턴스는 `terraform apply`로 다시 켜지지 않는다. `aws ec2 start-instances`로 켠다. 켜면 다시 480분 예약이 걸린다.
- **예산 알림**: bootstrap에서 월 $50 기준으로 50%·80%(실제), 100%(예측)에 메일을 보낸다. 계정 전체 비용 기준이다.
- **비밀 값**: DB 비밀번호와 내부 SSH 키가 state 파일과 user_data에 평문으로 들어간다. 실험 전용 값이고 destroy하면 같이 사라진다. `*.tfstate`와 `*.tfvars`는 `.gitignore`에 들어 있다.
- **AMI 고정**: 최신 AL2023을 쓰되, 생성한 뒤에는 AMI가 바뀌어도 인스턴스를 다시 만들지 않는다(`ignore_changes`).
- **비용 (대략)**: 6대 기준 시간당 약 $1. apply 전에 요금표로 확인한다.

## 아직 실제 apply로 확인하지 않은 것

작성 환경에 AWS 자격 증명이 없어서 `terraform validate`, `terraform test`(mock), 부팅 스크립트 렌더링과 `bash -n`까지만 확인했다. 첫 apply에서는 다음을 먼저 본다.

| 항목 | 실패하면 |
|---|---|
| AL2023에서 MySQL 공식 저장소 client 설치 | 부팅 스크립트가 Docker로 감싼 `mysql`로 자동 전환한다. 다만 폴러 호출이 느려지니 `check.sh` 출력을 확인한다 |
| k6 릴리스 다운로드 (`k6_version`) | 변수로 버전을 바꾼다 |
| m7i 용량과 cluster placement group | `use_placement_group = false` |
| Debezium이 `kafka-connect` 별칭으로 REST를 알린다 | `register-connectors.sh` 출력에서 RUNNING인지 확인한다 |
