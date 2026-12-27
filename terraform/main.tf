terraform {
  required_version = ">= 1.11"
  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 6.0" }
  }
  # Remote, encrypted, locked state. Bucket name is passed at init (see README).
  backend "s3" {
    key          = "weather/terraform.tfstate"
    encrypt      = true
    use_lockfile = true
  }
}

provider "aws" {
  region = var.region
  default_tags { tags = { Project = var.name } }
}

data "aws_availability_zones" "available" { state = "available" }
data "aws_caller_identity" "current" {}

# ---------- Network: public (ALB), private (pods), isolated (database) ----------
module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "~> 6.0"

  name             = var.name
  cidr             = "10.0.0.0/16"
  azs              = slice(data.aws_availability_zones.available.names, 0, 2)
  public_subnets   = var.public_subnets
  private_subnets  = ["10.0.1.0/24", "10.0.2.0/24"]
  database_subnets = ["10.0.201.0/24", "10.0.202.0/24"]

  enable_nat_gateway = true
  single_nat_gateway = true # cost over availability; see GUIDE.md

  public_subnet_tags  = { "kubernetes.io/role/elb" = 1 }
  private_subnet_tags = { "kubernetes.io/role/internal-elb" = 1 }
}

# ---------- Kubernetes: EKS Auto Mode ----------
module "eks" {
  source  = "terraform-aws-modules/eks/aws"
  version = "~> 21.0"

  name               = var.name
  kubernetes_version = var.kubernetes_version
  vpc_id             = module.vpc.vpc_id
  subnet_ids         = module.vpc.private_subnets

  # Public endpoint so GitHub-hosted runners can deploy. Access still requires IAM.
  endpoint_public_access = true

  compute_config = {
    enabled    = true
    node_pools = ["general-purpose", "system"]
  }

  enable_cluster_creator_admin_permissions = true

  access_entries = {
    github = {
      principal_arn = aws_iam_role.github.arn
      policy_associations = {
        deploy = {
          policy_arn   = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSEditPolicy"
          access_scope = { type = "namespace", namespaces = [var.name] }
        }
      }
    }
  }
}

# ---------- Database ----------
resource "aws_security_group" "db" {
  name_prefix = "${var.name}-db-"
  description = "PostgreSQL from the EKS cluster only"
  vpc_id      = module.vpc.vpc_id
}

resource "aws_vpc_security_group_ingress_rule" "db" {
  security_group_id            = aws_security_group.db.id
  referenced_security_group_id = module.eks.cluster_primary_security_group_id
  description                  = "PostgreSQL from pods"
  from_port                    = 5432
  to_port                      = 5432
  ip_protocol                  = "tcp"
}

resource "aws_db_instance" "this" {
  identifier     = var.name
  engine         = "postgres"
  engine_version = "16"
  instance_class = "db.t4g.micro"

  allocated_storage     = 20
  max_allocated_storage = 100
  storage_encrypted     = true

  db_name                             = "weather"
  username                            = "dbadmin"
  manage_master_user_password         = true # generated and kept in Secrets Manager
  iam_database_authentication_enabled = true

  db_subnet_group_name   = module.vpc.database_subnet_group_name
  vpc_security_group_ids = [aws_security_group.db.id]
  publicly_accessible    = false
  multi_az               = var.production

  backup_retention_period   = 7
  copy_tags_to_snapshot     = true
  deletion_protection       = var.production
  skip_final_snapshot       = !var.production
  final_snapshot_identifier = "${var.name}-final"
}

# ---------- Image registry ----------
resource "aws_ecr_repository" "this" {
  for_each             = toset(["backend", "frontend"])
  name                 = "${var.name}/${each.key}"
  image_tag_mutability = "IMMUTABLE"
  force_delete         = !var.production
  image_scanning_configuration { scan_on_push = true }
}

# ---------- Pod permissions: one IAM role per job (least privilege) ----------
locals {
  db_user_arn = "arn:aws:rds-db:${var.region}:${data.aws_caller_identity.current.account_id}:dbuser:${aws_db_instance.this.resource_id}"

  pod_permissions = {
    api       = { action = "rds-db:connect", resource = "${local.db_user_arn}/weather_ro" }
    collector = { action = "rds-db:connect", resource = "${local.db_user_arn}/weather_rw" }
    migrate   = { action = "secretsmanager:GetSecretValue", resource = aws_db_instance.this.master_user_secret[0].secret_arn }
  }
}

resource "aws_iam_role" "pod" {
  for_each = local.pod_permissions
  name     = "${var.name}-${each.key}"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "pods.eks.amazonaws.com" }
      Action    = ["sts:AssumeRole", "sts:TagSession"]
    }]
  })
}

resource "aws_iam_role_policy" "pod" {
  for_each = local.pod_permissions
  name     = "access"
  role     = aws_iam_role.pod[each.key].id
  policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Effect = "Allow", Action = each.value.action, Resource = each.value.resource }]
  })
}

resource "aws_eks_pod_identity_association" "pod" {
  for_each        = local.pod_permissions
  cluster_name    = module.eks.cluster_name
  namespace       = var.name
  service_account = each.key
  role_arn        = aws_iam_role.pod[each.key].arn
}

# ---------- GitHub Actions: short-lived credentials via OIDC, no stored keys ----------
resource "aws_iam_openid_connect_provider" "github" {
  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]
}

resource "aws_iam_role" "github" {
  name = "${var.name}-github-deploy"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Federated = aws_iam_openid_connect_provider.github.arn }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = {
          "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com"
          # Only this repository, only jobs in the "production" environment
          "token.actions.githubusercontent.com:sub" = "${var.github_subject}:environment:production"
        }
      }
    }]
  })
}

resource "aws_iam_role_policy" "github" {
  name = "push-and-deploy"
  role = aws_iam_role.github.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Effect = "Allow", Action = "ecr:GetAuthorizationToken", Resource = "*" },
      { Effect = "Allow", Action = "eks:DescribeCluster", Resource = module.eks.cluster_arn },
      {
        Effect = "Allow"
        Action = [
          "ecr:BatchCheckLayerAvailability", "ecr:InitiateLayerUpload", "ecr:UploadLayerPart",
          "ecr:CompleteLayerUpload", "ecr:PutImage", "ecr:BatchGetImage", "ecr:DescribeImages",
        ]
        Resource = [for r in aws_ecr_repository.this : r.arn]
      },
    ]
  })
}

# ---------- Monitoring ----------
resource "aws_cloudwatch_log_group" "app" {
  name              = "/aws/containerinsights/${var.name}/application"
  retention_in_days = 14
}

resource "aws_iam_role" "cloudwatch" {
  name               = "${var.name}-cloudwatch"
  assume_role_policy = aws_iam_role.pod["api"].assume_role_policy
}

resource "aws_iam_role_policy_attachment" "cloudwatch" {
  role       = aws_iam_role.cloudwatch.name
  policy_arn = "arn:aws:iam::aws:policy/CloudWatchAgentServerPolicy"
}

resource "aws_eks_addon" "cloudwatch" {
  cluster_name = module.eks.cluster_name
  addon_name   = "amazon-cloudwatch-observability"
  pod_identity_association {
    service_account = "cloudwatch-agent"
    role_arn        = aws_iam_role.cloudwatch.arn
  }

  # Auto-instrumentation injects init containers that break the "restricted" Pod Security
  # standard. We use only logs and metrics, so it is turned off.
  configuration_values = jsonencode({ manager = { applicationSignals = { autoMonitor = { monitorAllServices = false } } } })

  depends_on = [aws_cloudwatch_log_group.app]
}

# Needed by the HorizontalPodAutoscaler
resource "aws_eks_addon" "metrics_server" {
  cluster_name = module.eks.cluster_name
  addon_name   = "metrics-server"
}

# CloudWatch cannot publish to a topic encrypted with the AWS-managed SNS key,
# so the topic needs our own key with a policy that lets CloudWatch use it.
resource "aws_kms_key" "alerts" {
  description             = "${var.name} alert topic"
  enable_key_rotation     = true
  deletion_window_in_days = 7
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "AccountAdministration"
        Effect    = "Allow"
        Principal = { AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root" }
        Action    = "kms:*"
        Resource  = "*"
      },
      {
        Sid       = "CloudWatchAlarmsPublish"
        Effect    = "Allow"
        Principal = { Service = "cloudwatch.amazonaws.com" }
        Action    = ["kms:Decrypt", "kms:GenerateDataKey*"]
        Resource  = "*"
      }
    ]
  })
}

resource "aws_sns_topic" "alerts" {
  name              = "${var.name}-alerts"
  kms_master_key_id = aws_kms_key.alerts.arn
}

resource "aws_sns_topic_subscription" "email" {
  topic_arn = aws_sns_topic.alerts.arn
  protocol  = "email"
  endpoint  = var.alert_email
}

resource "aws_cloudwatch_log_metric_filter" "collected" {
  name           = "${var.name}-collected"
  log_group_name = aws_cloudwatch_log_group.app.name
  pattern        = "COLLECT_OK"
  metric_transformation {
    name      = "CollectSuccess"
    namespace = var.name
    value     = "1"
  }
}

# Fires when no successful collection happened for 45 minutes
resource "aws_cloudwatch_metric_alarm" "stale_data" {
  alarm_name          = "${var.name}-stale-data"
  namespace           = var.name
  metric_name         = "CollectSuccess"
  statistic           = "Sum"
  period              = 900
  evaluation_periods  = 3
  threshold           = 1
  comparison_operator = "LessThanThreshold"
  treat_missing_data  = "breaching"
  alarm_actions       = [aws_sns_topic.alerts.arn]
}

resource "aws_cloudwatch_metric_alarm" "db_storage" {
  alarm_name          = "${var.name}-db-storage"
  namespace           = "AWS/RDS"
  metric_name         = "FreeStorageSpace"
  dimensions          = { DBInstanceIdentifier = aws_db_instance.this.identifier }
  statistic           = "Minimum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 2000000000
  comparison_operator = "LessThanThreshold"
  alarm_actions       = [aws_sns_topic.alerts.arn]
}

# ---------- Values needed by GitHub and kubectl ----------
output "github_variables" {
  value = {
    AWS_REGION    = var.region
    AWS_ROLE_ARN  = aws_iam_role.github.arn
    CLUSTER_NAME  = module.eks.cluster_name
    DB_HOST       = aws_db_instance.this.address
    DB_SECRET_ARN = aws_db_instance.this.master_user_secret[0].secret_arn
  }
}
