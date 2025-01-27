terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

provider "aws" {
  region = "us-east-1"
}

data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

locals {
    aws_account_id = data.aws_caller_identity.current.account_id
    aws_region     = data.aws_region.current.name
}

module "realtime" {
  source                 = "./modules/realtime-dynamodb-stream"
  aws_region             = local.aws_region
  workflow_table_name    = "WorkflowStatus"
  connections_table_name = "ActiveConnections"
  stage_name             = "prod"
  prefix                 = "realtime-dynamodb-stream"
}