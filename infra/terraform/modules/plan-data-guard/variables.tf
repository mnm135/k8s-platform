variable "readable_object_arns" {
  description = "S3 object ARNs the plan role may still read (the Terraform state of its own stacks)."
  type        = list(string)

  validation {
    condition     = length(var.readable_object_arns) > 0
    error_message = "readable_object_arns needs at least the state objects, or terraform plan cannot read its state."
  }
}
