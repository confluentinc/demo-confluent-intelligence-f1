variable "region" {
  description = "AWS region for all shared workshop infrastructure"
  type        = string
  default     = "us-east-1"
}

variable "owner_email" {
  description = "Email tagged on all shared AWS resources"
  type        = string
}

variable "prefix" {
  description = "Naming prefix for the shared workshop resources (e.g. f1-workshop)"
  type        = string
  default     = "f1-workshop"
}

variable "attendee_count" {
  description = "Accepted for compatibility with workshop tooling. Shared Postgres capacity is fixed by postgres_max_replication_slots so a resumed run with a different attendee count does not modify EC2 user_data."
  type        = number
  default     = 50
}

variable "postgres_max_replication_slots" {
  description = "Shared Postgres replication-slot and WAL-sender capacity. The default supports the accelerator's 95-account maximum plus ten spare slots. Treat a changed value as an instance-replacement migration; see POSTGRES-PASSWORD-MIGRATION.md."
  type        = number
  default     = 105

  validation {
    condition     = var.postgres_max_replication_slots >= 1 && floor(var.postgres_max_replication_slots) == var.postgres_max_replication_slots
    error_message = "postgres_max_replication_slots must be a positive whole number."
  }
}

variable "simulator_vpc_cidr" {
  description = "CIDR for the dedicated simulator VPC. Must be an IPv4 /16: two /24 public subnets are carved from it."
  type        = string
  default     = "10.42.0.0/16"

  validation {
    condition     = can(cidrnetmask(var.simulator_vpc_cidr)) && endswith(var.simulator_vpc_cidr, "/16")
    error_message = "simulator_vpc_cidr must be an IPv4 /16 block (e.g. 10.42.0.0/16); the /24 subnets are carved from it."
  }
}

variable "postgres_instance_type" {
  description = "EC2 instance type for the shared Postgres host"
  type        = string
  default     = "t3.large"
}

variable "ssh_ingress_cidr" {
  description = "CIDR blocks allowed to reach the shared Postgres host over SSH. Leave empty unless temporary operator access is required."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for cidr in var.ssh_ingress_cidr : can(cidrnetmask(cidr))])
    error_message = "Every ssh_ingress_cidr entry must be a valid IPv4 CIDR block."
  }
}

variable "confluent_egress_region" {
  description = "Region whose Confluent Cloud managed-connector egress IP ranges are allowed to reach Postgres. Leave empty to use the AWS region above, which is where the workshop's Confluent clusters are created."
  type        = string
  default     = ""
}

variable "postgres_extra_ingress_cidrs" {
  description = "Additional CIDR blocks allowed to reach Postgres on 5432 (e.g. an organizer's /32 for debugging). The Confluent connector egress ranges are added automatically. Entries must not be a /0."
  type        = list(string)
  default     = []
}

variable "postgres_teardown_after_hours" {
  description = "Terminate the shared Postgres host this many hours after it is created, via a one-time EventBridge Scheduler job. Size it to cover workshop prep, the event and any rehearsal; 0 disables it. Terraform will show the instance as missing afterwards."
  type        = number
  default     = 72
}

# --- Injected by wsa on every shared-infra apply (see workshop-setup-accelerator
# injectSharedInfraVars). Declared so Terraform accepts the -var flags; this
# workshop does not implement CloudWatch monitoring, so alert_email is unused. ---

variable "run_id" {
  description = "wsa run ID, passed on every shared apply for run tagging / orphan detection across runs"
  type        = string
  default     = ""
}

variable "alert_email" {
  description = "CloudWatch alarm SNS email (defaults to owner_email in wsa when monitoring is on). Accepted but unused — this workshop's shared infra does not create CloudWatch alarms."
  type        = string
  default     = ""
}
