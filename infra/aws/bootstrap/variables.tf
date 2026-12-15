variable "region" {
  description = "AWS 리전"
  type        = string
  default     = "ap-northeast-2"
}

variable "budget_limit_usd" {
  description = "월 예산 한도(USD). 계정 전체 비용 기준으로 50%·80% 실제, 100% 예측에서 메일을 보낸다"
  type        = number
  default     = 50
}

variable "budget_email" {
  description = "예산 알림을 받을 메일. 비워 두면 예산을 만들지 않는다 (terraform.tfvars에만 적고 커밋하지 않는다)"
  type        = string
  default     = ""
}
