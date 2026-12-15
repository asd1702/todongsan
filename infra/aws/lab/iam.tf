# node   : DB·앱·Kafka 호스트. SSM 접속 + ECR pull
# loadgen: 실험 러너. SSM 접속 + ECR push(이미지 빌드) + 결과 버킷 쓰기

data "aws_iam_policy_document" "ec2_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

locals {
  role_policies = {
    node = [
      "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore",
      "arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryReadOnly",
    ]
    loadgen = [
      "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore",
      "arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryPowerUser",
    ]
  }
  role_policy_pairs = merge([
    for role, arns in local.role_policies : { for arn in arns : "${role}:${basename(arn)}" => { role = role, arn = arn } }
  ]...)
}

resource "aws_iam_role" "lab" {
  for_each           = local.role_policies
  name               = "${local.name}-${each.key}"
  assume_role_policy = data.aws_iam_policy_document.ec2_assume.json
}

resource "aws_iam_role_policy_attachment" "lab" {
  for_each   = local.role_policy_pairs
  role       = aws_iam_role.lab[each.value.role].name
  policy_arn = each.value.arn
}

data "aws_iam_policy_document" "results_write" {
  statement {
    actions   = ["s3:ListBucket"]
    resources = ["arn:aws:s3:::${local.results_bucket}"]
  }
  statement {
    actions   = ["s3:GetObject", "s3:PutObject"]
    resources = ["arn:aws:s3:::${local.results_bucket}/*"]
  }
}

resource "aws_iam_role_policy" "loadgen_results" {
  name   = "results-bucket-write"
  role   = aws_iam_role.lab["loadgen"].id
  policy = data.aws_iam_policy_document.results_write.json
}

resource "aws_iam_instance_profile" "lab" {
  for_each = aws_iam_role.lab
  name     = each.value.name
  role     = each.value.name
}
