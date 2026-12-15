# 실험 환경 전용 비밀번호·키. state와 user_data에 평문으로 남는다:
# state 파일은 커밋하지 않고, lab을 destroy하면 함께 사라지는 값만 둔다.

resource "random_password" "db" {
  for_each = toset(["market_root", "market_app", "mp_root", "mp_app", "debezium"])
  length   = 24
  special  = false # JDBC URL·셸·JSON에 그대로 넣을 수 있게
}

# loadgen → 다른 호스트 SSH (VPC 내부 전용, 외부 22번은 닫혀 있음)
resource "tls_private_key" "internal" {
  algorithm = "ED25519"
}
