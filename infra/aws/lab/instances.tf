data "aws_ssm_parameter" "al2023" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
}

locals {
  ami_id = var.ami_id != "" ? var.ami_id : data.aws_ssm_parameter.al2023.insecure_value

  common_vars = {
    hosts_block           = local.hosts_block
    authorized_key        = trimspace(tls_private_key.internal.public_key_openssh)
    auto_shutdown_minutes = var.auto_shutdown_minutes
  }

  role_vars = {
    db = { for k, db in local.databases : k => merge(db, {
      mysql_image       = var.images.mysql
      debezium_password = random_password.db["debezium"].result
    }) }
    app = {
      ecr_registry = local.ecr_registry
    }
    kafka = {
      kafka_image   = var.images.kafka
      connect_image = var.images.connect
    }
    loadgen = {
      private_key      = tls_private_key.internal.private_key_openssh
      bench_env        = local.bench_env
      repo_url         = var.repo_url
      repo_ref         = var.repo_ref
      k6_version       = var.k6_version
      mysql_image      = var.images.mysql
      ssh_hosts        = join(" ", [for k in keys(local.hosts) : k if k != "loadgen"])
      build_images_b64 = filebase64("${path.module}/files/build-images.sh")
      dockerfile_b64   = filebase64("${path.module}/files/Dockerfile.lab")
      register_b64     = filebase64("${path.module}/files/register-connectors.sh")
      check_b64        = filebase64("${path.module}/files/check.sh")
    }
  }

  # 역할마다 변수 모양이 달라서, 렌더링한 문자열끼리 합친다
  role_scripts = merge(
    { for k, h in local.hosts : k => templatefile("${path.module}/templates/db.sh.tftpl", local.role_vars.db[k]) if h.role == "db" },
    { for k, h in local.hosts : k => templatefile("${path.module}/templates/app.sh.tftpl", local.role_vars.app) if h.role == "app" },
    { for k, h in local.hosts : k => templatefile("${path.module}/templates/kafka.sh.tftpl", local.role_vars.kafka) if h.role == "kafka" },
    { for k, h in local.hosts : k => templatefile("${path.module}/templates/loadgen.sh.tftpl", local.role_vars.loadgen) if h.role == "loadgen" },
  )

  user_data = {
    for k, h in local.hosts : k => join("\n", [
      templatefile("${path.module}/templates/common.sh.tftpl", merge(local.common_vars, { hostname = k })),
      local.role_scripts[k],
      "echo \"lab user-data done: ${k}\"",
    ])
  }
}

resource "aws_instance" "host" {
  for_each = local.hosts

  ami                    = local.ami_id
  instance_type          = var.instance_types[each.key]
  subnet_id              = aws_subnet.lab.id
  private_ip             = local.ips[each.key]
  vpc_security_group_ids = [aws_security_group.lab.id]
  iam_instance_profile   = aws_iam_instance_profile.lab[each.value.role == "loadgen" ? "loadgen" : "node"].name
  placement_group        = var.use_placement_group ? aws_placement_group.lab[0].name : null

  # 자동 종료(auto_shutdown_minutes)는 terminate가 아니라 stop: state와 어긋나지 않는다
  instance_initiated_shutdown_behavior = "stop"

  user_data_base64            = base64gzip(local.user_data[each.key])
  user_data_replace_on_change = true

  metadata_options {
    http_tokens                 = "required"
    http_put_response_hop_limit = 2 # 컨테이너 안에서 IMDS(ECR 자격 증명 등)를 쓸 수 있게
  }

  root_block_device {
    volume_type           = "gp3"
    volume_size           = each.value.volume_gb
    iops                  = each.value.role == "db" ? var.db_volume.iops : 3000
    throughput            = each.value.role == "db" ? var.db_volume.throughput : 125
    encrypted             = true
    delete_on_termination = true
  }

  tags = {
    Name = "${local.name}-${each.key}"
    Role = each.value.role
  }

  lifecycle {
    # 최신 AMI가 바뀌어도 측정 기간 중 인스턴스를 다시 만들지 않는다
    ignore_changes = [ami]
  }

  depends_on = [
    aws_route_table_association.lab,
    aws_iam_role_policy_attachment.lab,
  ]
}
