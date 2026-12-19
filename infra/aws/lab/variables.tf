variable "region" {
  description = "AWS 리전"
  type        = string
  default     = "ap-northeast-2"
}

variable "availability_zone" {
  description = "모든 호스트를 한 AZ에 둔다 (AZ 간 왕복 지연이 측정에 섞이지 않게)"
  type        = string
  default     = "ap-northeast-2a"
}

variable "vpc_cidr" {
  type    = string
  default = "10.40.0.0/16"
}

variable "subnet_cidr" {
  description = "호스트 사설 IP는 이 대역에서 고정으로 정한다 (locals.tf)"
  type        = string
  default     = "10.40.1.0/24"
}

variable "instance_types" {
  description = "역할별 인스턴스 타입. 버스트형(t3/t4g)은 CPU 크레딧 때문에 측정값이 흔들리므로 쓰지 않는다"
  type        = map(string)
  default = {
    "db-market"  = "m7i.large"
    "db-mp"      = "m7i.large"
    "app-market" = "m7i.xlarge"
    "app-mp"     = "m7i.xlarge"
    "kafka"      = "m7i.large"
    "loadgen"    = "m7i.large"
  }

  validation {
    condition     = alltrue([for t in values(var.instance_types) : !can(regex("^t[0-9]", t))])
    error_message = "버스트형 인스턴스(t*)는 측정에 쓰지 않는다."
  }
}

variable "use_placement_group" {
  description = "cluster placement group으로 호스트 간 지연을 줄이고 고르게 한다. 용량 부족(InsufficientInstanceCapacity)이 나면 false로"
  type        = bool
  default     = true
}

variable "db_volume" {
  description = "DB 호스트 루트 볼륨(gp3). MySQL 데이터가 여기 있다. 바꾸면 COMMIT 지연이 바뀌므로 결과에 함께 적는다"
  type = object({
    size_gb    = number
    iops       = number
    throughput = number
  })
  default = {
    size_gb    = 50
    iops       = 3000
    throughput = 125
  }
}

variable "ami_id" {
  description = "비워 두면 최신 Amazon Linux 2023 x86_64. 측정 기간 중에는 고정되도록 생성 후 AMI 변경은 무시한다"
  type        = string
  default     = ""
}

variable "auto_shutdown_minutes" {
  description = "부팅 후 이 시간이 지나면 인스턴스를 끈다(stop). 잊고 켜 둔 채로 두는 것을 막는 안전장치. 0이면 끔"
  type        = number
  default     = 480
}

variable "repo_url" {
  description = "loadgen에 받을 저장소"
  type        = string
  default     = "https://github.com/asd1702/todongsan.git"
}

variable "repo_ref" {
  description = "loadgen에 체크아웃할 브랜치·태그·커밋 (실험 스크립트 기준)"
  type        = string
  default     = "main"
}

variable "images" {
  description = "인프라 컨테이너 이미지. 로컬 실험(infra/docker-compose*.yml)과 같은 태그"
  type = object({
    mysql   = string
    kafka   = string
    connect = string
  })
  default = {
    mysql   = "mysql:8.4"
    kafka   = "apache/kafka:3.9.1"
    connect = "quay.io/debezium/connect:3.0"
  }
}

variable "k6_version" {
  description = "loadgen에 설치할 k6 버전 (로컬은 grafana/k6:latest였다. 실제 버전을 결과에 남긴다)"
  type        = string
  default     = "1.3.0"
}
