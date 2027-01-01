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
  description = "Internal ALB behind /api/*: ARN and its suffix (the CloudWatch dimension), DNS name and VPC."
  type = object({
    arn        = string
    arn_suffix = string
    dns_name   = string
    vpc_id     = string
  })
}

variable "load_balancer_security_group_id" {
  description = "Security group of the load balancer. The module opens it to CloudFront only."
  type        = string
}

variable "alarm_topic_arn" {
  description = "SNS topic that receives the alarms."
  type        = string
}
