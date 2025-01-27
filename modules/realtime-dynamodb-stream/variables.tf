variable "aws_region" {
  type    = string
  default = "us-east-1"
}

variable "workflow_table_name" {
  type    = string
  default = "WorkflowStatus"
}

variable "connections_table_name" {
  type    = string
  default = "ActiveConnections"
}

variable "stage_name" {
  type    = string
  default = "prod"
}

variable "prefix" {
  type    = string
  default = "dynamodb-realtime"
}