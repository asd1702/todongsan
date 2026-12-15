# AWS 자격 증명 없이 plan을 검증한다 (mock provider).
#   terraform test

mock_provider "aws" {
  mock_data "aws_ssm_parameter" {
    defaults = {
      insecure_value = "ami-0123456789abcdef0"
    }
  }
  mock_data "aws_iam_policy_document" {
    defaults = {
      json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}"
    }
  }
}

mock_provider "random" {}
mock_provider "tls" {}

override_data {
  target = data.terraform_remote_state.bootstrap
  values = {
    outputs = {
      results_bucket = "todongsan-bench-results-123456789012"
      ecr_registry   = "123456789012.dkr.ecr.ap-northeast-2.amazonaws.com"
    }
  }
}

run "six_hosts_with_fixed_ips" {
  command = plan

  assert {
    condition     = length(aws_instance.host) == 6
    error_message = "호스트는 6대여야 한다"
  }

  assert {
    condition = alltrue([
      aws_instance.host["db-market"].private_ip == "10.40.1.11",
      aws_instance.host["db-mp"].private_ip == "10.40.1.12",
      aws_instance.host["app-market"].private_ip == "10.40.1.21",
      aws_instance.host["app-mp"].private_ip == "10.40.1.22",
      aws_instance.host["kafka"].private_ip == "10.40.1.31",
      aws_instance.host["loadgen"].private_ip == "10.40.1.41",
    ])
    error_message = "사설 IP가 /etc/hosts에 적는 값과 달라졌다"
  }

  assert {
    condition     = aws_instance.host["loadgen"].iam_instance_profile == "todongsan-bench-loadgen"
    error_message = "loadgen만 ECR push·결과 버킷 쓰기 역할을 가져야 한다"
  }

  assert {
    condition     = alltrue([for k in ["db-market", "db-mp", "app-market", "app-mp", "kafka"] : aws_instance.host[k].iam_instance_profile == "todongsan-bench-node"])
    error_message = "loadgen 외 호스트는 node 역할이어야 한다"
  }

  assert {
    condition     = aws_instance.host["db-market"].root_block_device[0].iops == 3000 && aws_instance.host["db-market"].root_block_device[0].throughput == 125
    error_message = "DB 볼륨 성능이 변수와 다르다"
  }

  assert {
    condition     = alltrue([for i in aws_instance.host : i.instance_initiated_shutdown_behavior == "stop"])
    error_message = "자동 종료는 stop이어야 한다"
  }

  assert {
    condition     = length(aws_placement_group.lab) == 1
    error_message = "기본값은 cluster placement group 사용"
  }
}

run "no_public_ingress" {
  command = plan

  assert {
    condition = alltrue([
      aws_vpc_security_group_ingress_rule.intra.cidr_ipv4 == null,
      aws_vpc_security_group_ingress_rule.intra.cidr_ipv6 == null,
      aws_vpc_security_group_ingress_rule.intra.prefix_list_id == null,
    ])
    error_message = "인바운드는 같은 보안 그룹에서만 허용해야 한다"
  }
}

run "rejects_burstable_instances" {
  command = plan

  variables {
    instance_types = {
      "db-market"  = "t3.large"
      "db-mp"      = "m7i.large"
      "app-market" = "m7i.xlarge"
      "app-mp"     = "m7i.xlarge"
      "kafka"      = "m7i.large"
      "loadgen"    = "m7i.large"
    }
  }

  expect_failures = [var.instance_types]
}

run "placement_group_can_be_disabled" {
  command = plan

  variables {
    use_placement_group = false
  }

  assert {
    condition     = length(aws_placement_group.lab) == 0
    error_message = "placement group을 끌 수 있어야 한다"
  }
}
