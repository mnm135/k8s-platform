data "aws_default_tags" "current" {}

locals {
  node_tags = merge(data.aws_default_tags.current.tags, { Name = "${var.name}-system" })
}
