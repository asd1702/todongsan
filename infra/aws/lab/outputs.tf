output "hosts" {
  description = "역할별 인스턴스"
  value = {
    for k, i in aws_instance.host : k => {
      id         = i.id
      type       = i.instance_type
      private_ip = i.private_ip
    }
  }
}

output "connect_loadgen" {
  description = "loadgen 접속 (session-manager-plugin 필요). 들어가면 sudo -iu ec2-user"
  value       = "aws ssm start-session --region ${var.region} --target ${aws_instance.host["loadgen"].id}"
}

output "results_bucket" {
  value = local.results_bucket
}

output "bench_env" {
  description = "loadgen의 ~/lab/bench.env.aws와 같은 내용"
  value       = local.bench_env
  sensitive   = true
}
