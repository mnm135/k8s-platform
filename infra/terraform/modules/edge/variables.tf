variable "name" {
  description = "Name prefix of the resources, for example k8s-platform-dev."
  type        = string
}

variable "hostname" {
  description = "Public name of the application. The certificates of CloudFront and of the load balancer must cover it."
  type        = string
}

variable "zone_id" {
  description = "Hosted zone for the alias records of hostname."
  type        = string
}

variable "certificate_arn" {
  description = "Certificate for hostname in us-east-1, the only region CloudFront reads."
  type        = string

  validation {
    condition     = can(regex("^arn:aws:acm:us-east-1:", var.certificate_arn))
    error_message = "certificate_arn must be an ACM certificate in us-east-1."
  }
}

variable "load_balancer" {
  description = "Internal ALB behind /api/*: ARN and its suffix (the CloudWatch dimension), DNS name, VPC and the security group that decides who may connect."
  type = object({
    arn               = string
    arn_suffix        = string
    dns_name          = string
    vpc_id            = string
    security_group_id = string
  })
}

variable "frontend_bucket_name" {
  description = "Globally unique name of the bucket with the static frontend."
  type        = string
}

variable "rate_limit" {
  description = "Requests one IP address may send in a minute before the web ACL blocks it."
  type        = number
  default     = 300

  validation {
    condition = (
      var.rate_limit >= 10 &&
      var.rate_limit <= 2000000000 &&
      floor(var.rate_limit) == var.rate_limit
    )
    error_message = "rate_limit must be a whole number from 10 to 2000000000 (AWS WAF limits)."
  }
}

variable "post_rate_limit" {
  description = "POST requests one IP address may send in a minute before the web ACL blocks its POST requests. Every order sends an e-mail."
  type        = number
  default     = 20

  validation {
    condition = (
      var.post_rate_limit >= 10 &&
      var.post_rate_limit < var.rate_limit &&
      floor(var.post_rate_limit) == var.post_rate_limit
    )
    error_message = "post_rate_limit must be a whole number from 10 (AWS WAF limit) and below rate_limit."
  }
}

variable "alarm_topic_arn" {
  description = "SNS topic that receives the alarms."
  type        = string
}
