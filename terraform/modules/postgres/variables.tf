variable "aws_region" {
  description = "AWS region"
  type        = string
}

variable "instance_type" {
  description = "EC2 instance type. Sized up from the demo default because one shared Postgres serves every attendee's CDC connector."
  type        = string
  default     = "t3.large"
}

variable "max_replication_slots" {
  description = "Postgres max_replication_slots / max_wal_senders. Must be >= the number of workshop attendees (one CDC replication slot per attendee), plus headroom."
  type        = number
  default     = 40
}

variable "key_pair_name" {
  description = "EC2 key pair name for SSH access (optional)"
  type        = string
  default     = ""
}

variable "ssh_ingress_cidr" {
  description = "CIDR blocks allowed to reach SSH. Empty by default because normal workshop operation does not require SSH."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for cidr in var.ssh_ingress_cidr : can(cidrnetmask(cidr))])
    error_message = "Every ssh_ingress_cidr entry must be a valid IPv4 CIDR block."
  }
}

variable "owner_email" {
  description = "Owner email for AWS resource tagging"
  type        = string
}

variable "name_prefix" {
  description = "Prefix for AWS resource names (e.g. RIVER-RACING-PROD). Lowercased internally where AWS requires."
  type        = string
}

variable "db_ingress_cidrs" {
  description = "CIDR blocks allowed to reach Postgres on 5432. Normally Confluent's managed-connector egress ranges, supplied by terraform/aws-shared. Must be non-empty and must not contain a catch-all range."
  type        = list(string)

  validation {
    condition     = length(var.db_ingress_cidrs) > 0
    error_message = "db_ingress_cidrs must not be empty: the CDC connector would have no way in."
  }

  validation {
    condition     = alltrue([for cidr in var.db_ingress_cidrs : can(cidrnetmask(cidr)) && !endswith(cidr, "/0")])
    error_message = "Every db_ingress_cidrs entry must be a valid IPv4 CIDR and must not be a /0 (open to the internet)."
  }
}

variable "teardown_after_hours" {
  description = "Terminate the Postgres instance this many hours after creation via a one-time EventBridge Scheduler job. 0 disables the scheduled teardown."
  type        = number
  default     = 72

  validation {
    condition     = var.teardown_after_hours >= 0 && floor(var.teardown_after_hours) == var.teardown_after_hours
    error_message = "teardown_after_hours must be a non-negative whole number of hours."
  }
}
