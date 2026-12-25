variable "name" {
  type    = string
  default = "weather" # also the Kubernetes namespace
}

variable "region" {
  type    = string
  default = "eu-central-1"
}

variable "kubernetes_version" {
  type    = string
  default = "1.36"
}

variable "public_subnets" {
  type    = list(string)
  default = ["10.0.101.0/24", "10.0.102.0/24"] # must match k8s/app.yaml NetworkPolicy
}

variable "github_subject" {
  type        = string
  description = "OIDC subject prefix, e.g. repo:owner@123/weather-app@456"
}

variable "alert_email" {
  type = string
}

variable "production" {
  type        = bool
  default     = false
  description = "true = Multi-AZ database, deletion protection, final snapshot"
}
