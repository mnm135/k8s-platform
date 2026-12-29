variable "name" {
  description = "Prefix of every name (for example k8s-platform-dev)."
  type        = string
}

variable "cluster_name" {
  description = "EKS cluster whose pods get the IAM roles."
  type        = string
}

variable "namespace" {
  description = "Namespace of the orders app in the cluster."
  type        = string
}

variable "vpc_id" {
  description = "ID of the VPC."
  type        = string
}

variable "database_subnet_ids" {
  description = "Isolated subnets for RDS, one per Availability Zone."
  type        = list(string)

  validation {
    condition     = length(var.database_subnet_ids) >= 2
    error_message = "RDS needs subnets in at least two Availability Zones."
  }
}

variable "client_security_group_id" {
  description = "Security group that may connect to the database (nodes and their pods)."
  type        = string
}

variable "engine_version" {
  description = "Exact PostgreSQL version, the same as in the orders chart."
  type        = string

  validation {
    condition     = can(regex("^[0-9]{2}\\.[0-9]+$", var.engine_version))
    error_message = "engine_version must be an exact version, for example 18.7."
  }
}

variable "instance_class" {
  description = "RDS instance class."
  type        = string
  default     = "db.t4g.micro"
}

variable "allocated_storage" {
  description = "Size of the gp3 volume in GB."
  type        = number
  default     = 20
}

variable "multi_az" {
  description = "true: a standby in another zone (prod), at twice the price."
  type        = bool
}

variable "backup_retention_days" {
  description = "Days to keep automated backups."
  type        = number

  validation {
    condition     = var.backup_retention_days >= 1 && var.backup_retention_days <= 35
    error_message = "backup_retention_days must be between 1 and 35."
  }
}

variable "deletion_protection" {
  description = "true: RDS refuses to delete the database. Turn it off in a separate apply before a destroy."
  type        = bool
}

variable "retain_backups" {
  description = "true: a deleted database leaves a final snapshot and its automated backups. Needs kms_key_arn."
  type        = bool
}

variable "apply_immediately" {
  description = "false: changes of the database wait for the maintenance window."
  type        = bool
}

variable "kms_key_arn" {
  description = "Key for the database and its secrets, from a stack that is not destroyed. null: the module makes one and deletes it with the database."
  type        = string
  default     = null

  validation {
    condition     = var.kms_key_arn != null || !var.retain_backups
    error_message = "retain_backups needs kms_key_arn: backups cannot be restored without their key, and a key of this module is deleted with the database."
  }
}

variable "password_versions" {
  description = "Raise a number to set a new password. PostgreSQL gets it only with the next Argo CD sync."
  type = object({
    migrator = number
    app      = number
  })
  default = { migrator = 1, app = 1 }
}

variable "log_retention_days" {
  description = "Days to keep the PostgreSQL log in CloudWatch."
  type        = number
  default     = 7
}

variable "alarm_topic_arn" {
  description = "SNS topic that receives the alarms."
  type        = string
}

variable "ready_event_target_ids" {
  description = "EventBridge targets that are ready to receive events. The worker may publish only after they exist."
  type        = list(string)
}
