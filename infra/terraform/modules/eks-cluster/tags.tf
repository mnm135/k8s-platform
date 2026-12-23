data "aws_default_tags" "current" {}

locals {
  node_tags = merge(data.aws_default_tags.current.tags, { Name = "${var.name}-system" })

  volume_tags = {
    for key, value in data.aws_default_tags.current.tags : key => value
    if !contains(["managed-by", "stack"], key)
  }
}
