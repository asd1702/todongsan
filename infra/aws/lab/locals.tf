locals {
  name = "todongsan-bench"

  results_bucket = data.terraform_remote_state.bootstrap.outputs.results_bucket
  ecr_registry   = data.terraform_remote_state.bootstrap.outputs.ecr_registry

  # 역할별 호스트. 사설 IP를 고정해서 모든 호스트의 /etc/hosts를 user_data 한 번에 만든다 (인스턴스끼리 의존 순환 없음).
  # aliases: 기존 설정·스크립트가 쓰는 이름 (DB_HOST=market-mysql, kafka:29092 등)을 그대로 살린다.
  hosts = {
    "db-market" = {
      role      = "db"
      ip_index  = 11
      volume_gb = var.db_volume.size_gb
      aliases   = ["market-mysql"]
    }
    "db-mp" = {
      role      = "db"
      ip_index  = 12
      volume_gb = var.db_volume.size_gb
      aliases   = ["member-point-mysql"]
    }
    "app-market" = {
      role      = "app"
      ip_index  = 21
      volume_gb = 20
      aliases   = ["market-service"]
    }
    "app-mp" = {
      role      = "app"
      ip_index  = 22
      volume_gb = 20
      aliases   = ["member-point-service"]
    }
    "kafka" = {
      role      = "kafka"
      ip_index  = 31
      volume_gb = 30
      aliases   = ["kafka-connect"]
    }
    "loadgen" = {
      role      = "loadgen"
      ip_index  = 41
      volume_gb = 40
      aliases   = []
    }
  }

  ips = { for k, h in local.hosts : k => cidrhost(var.subnet_cidr, h.ip_index) }

  hosts_block = join("\n", [
    for k, h in local.hosts : join(" ", concat([local.ips[k], k], h.aliases))
  ])

  # DB 호스트별 MySQL 설정. server-id는 infra/docker-compose.yml과 같다.
  databases = {
    "db-market" = {
      container_name = "market-mysql"
      database       = "market"
      app_user       = "market_user"
      app_password   = random_password.db["market_app"].result
      root_password  = random_password.db["market_root"].result
      server_id      = 2
    }
    "db-mp" = {
      container_name = "member-point-mysql"
      database       = "memberpoint"
      app_user       = "memberpoint_user"
      app_password   = random_password.db["mp_app"].result
      root_password  = random_password.db["mp_root"].result
      server_id      = 1
    }
  }

  # loadgen의 ~/lab/bench.env.aws. 실험 스크립트(BENCH_TARGET=aws)가 읽는다.
  bench_env = <<-EOT
    BENCH_TARGET=aws
    AWS_REGION=${var.region}
    RESULTS_BUCKET=${local.results_bucket}
    ECR_REGISTRY=${local.ecr_registry}
    MARKET_DB_HOST=market-mysql
    MP_DB_HOST=member-point-mysql
    MARKET_MYSQL_ROOT_PASSWORD=${random_password.db["market_root"].result}
    MEMBERPOINT_MYSQL_ROOT_PASSWORD=${random_password.db["mp_root"].result}
    MARKET_DB_USERNAME=market_user
    MARKET_DB_PASSWORD=${random_password.db["market_app"].result}
    MEMBERPOINT_DB_USERNAME=memberpoint_user
    MEMBERPOINT_DB_PASSWORD=${random_password.db["mp_app"].result}
    DEBEZIUM_PASSWORD=${random_password.db["debezium"].result}
    MARKET_URL=http://market-service:8082
    MP_URL=http://member-point-service:8080
    CONNECT_URL=http://kafka-connect:8083
    KAFKA_BOOTSTRAP=kafka:29092
    MARKET_HOST=app-market
    MP_HOST=app-mp
    KAFKA_HOST=kafka
  EOT
}
