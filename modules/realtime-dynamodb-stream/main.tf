terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

provider "aws" {
  region = var.aws_region
}

########################################
# DYNAMODB TABLE (WorkflowStatus)
########################################
resource "aws_dynamodb_table" "workflow_status" {
  name           = var.workflow_table_name
  billing_mode   = "PAY_PER_REQUEST"
  hash_key       = "id"

  attribute {
    name = "id"
    type = "S"
  }

  stream_enabled   = true
  stream_view_type = "NEW_AND_OLD_IMAGES"
}

########################################
# DYNAMODB TABLE (Connections)
# To store active WebSocket connections
########################################
resource "aws_dynamodb_table" "connections" {
  name         = var.connections_table_name
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "connectionId"

  attribute {
    name = "connectionId"
    type = "S"
  }
}

########################################
# IAM ROLE & POLICIES FOR LAMBDAS
########################################
data "aws_iam_policy_document" "lambda_assume_role" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "lambda_role" {
  name               = "${var.prefix}-lambda-role"
  assume_role_policy = data.aws_iam_policy_document.lambda_assume_role.json
}

# Inline policy allowing:
# - Reading/writing the connections table
# - Reading from DynamoDB Streams
# - Posting to the WebSocket mgmt endpoint
# - Logging to CloudWatch
data "aws_iam_policy_document" "lambda_policy" {
  statement {
    actions = [
      "dynamodb:PutItem",
      "dynamodb:DeleteItem",
      "dynamodb:Query",
      "dynamodb:GetItem",
      "dynamodb:UpdateItem",
      "dynamodb:Scan",
    ]
    resources = [aws_dynamodb_table.connections.arn]
  }

  statement {
    actions = [
      "dynamodb:DescribeStream",
      "dynamodb:GetRecords",
      "dynamodb:GetShardIterator",
      "dynamodb:ListStreams"
    ]
    resources = [aws_dynamodb_table.workflow_status.stream_arn]
  }

  statement {
    actions = [
      "execute-api:ManageConnections"
    ]
    # TODO: specify an ARN
    resources = ["*"]
  }

  statement {
    actions   = ["logs:CreateLogGroup", "logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "lambda_policy_attach" {
  name   = "${var.prefix}-lambda-inline-policy"
  role   = aws_iam_role.lambda_role.id
  policy = data.aws_iam_policy_document.lambda_policy.json
}

########################################
# WEBSOCKET API (API Gateway v2)
########################################
resource "aws_apigatewayv2_api" "websocket_api" {
  name          = "${var.prefix}-websocket-api"
  protocol_type = "WEBSOCKET"
  route_selection_expression = "$request.body.action"
}

########################################
# LAMBDA: WEBSOCKET HANDLER
# Handles $connect, $disconnect, $default
########################################
resource "aws_lambda_function" "ws_handler_lambda" {
  function_name = "${var.prefix}-ws-handler"
  role          = aws_iam_role.lambda_role.arn
  runtime       = "nodejs22.x"

  filename       = "${path.module}/ws_handler.zip" 
  handler        = "index.handler"
  publish        = true
  # source_code_hash = filebase64sha256("${path.module}/ws_handler.zip")

  environment {
    variables = {
      CONNECTIONS_TABLE_NAME = aws_dynamodb_table.connections.name
      AWS_REGION             = var.aws_region
    }
  }
}

########################################
# INTEGRATIONS & ROUTES
########################################
resource "aws_apigatewayv2_integration" "ws_integration" {
  api_id          = aws_apigatewayv2_api.websocket_api.id
  integration_type = "AWS_PROXY"
  integration_uri  = aws_lambda_function.ws_handler_lambda.arn
  integration_method = "POST"
}

# $connect route
resource "aws_apigatewayv2_route" "connect_route" {
  api_id    = aws_apigatewayv2_api.websocket_api.id
  route_key = "$connect"
  target    = "integrations/${aws_apigatewayv2_integration.ws_integration.id}"
}

# $disconnect route
resource "aws_apigatewayv2_route" "disconnect_route" {
  api_id    = aws_apigatewayv2_api.websocket_api.id
  route_key = "$disconnect"
  target    = "integrations/${aws_apigatewayv2_integration.ws_integration.id}"
}

# $default route
resource "aws_apigatewayv2_route" "default_route" {
  api_id    = aws_apigatewayv2_api.websocket_api.id
  route_key = "$default"
  target    = "integrations/${aws_apigatewayv2_integration.ws_integration.id}"
}

########################################
# DEPLOYMENT & STAGE
########################################
resource "aws_apigatewayv2_deployment" "ws_deployment" {
  api_id = aws_apigatewayv2_api.websocket_api.id

  # Triggers redeployment when routes or integrations change
  depends_on = [
    aws_apigatewayv2_route.connect_route,
    aws_apigatewayv2_route.disconnect_route,
    aws_apigatewayv2_route.default_route
  ]
}

resource "aws_apigatewayv2_stage" "ws_stage" {
  api_id      = aws_apigatewayv2_api.websocket_api.id
  name        = var.stage_name
  deployment_id = aws_apigatewayv2_deployment.ws_deployment.id
  auto_deploy = true
}

########################################
# PERMISSIONS FOR WS HANDLER -> INVOKED BY APIGW
########################################
resource "aws_lambda_permission" "allow_apigw_invoke_ws" {
  statement_id  = "AllowAPIGatewayInvokeWS"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.ws_handler_lambda.arn
  principal     = "apigateway.amazonaws.com"
  source_arn    = "${aws_apigatewayv2_api.websocket_api.execution_arn}/*"
}

########################################
# LAMBDA: DYNAMODB STREAM PROCESSOR
# Pushes updates -> WebSocket clients
########################################
resource "aws_lambda_function" "ddb_stream_lambda" {
  function_name = "${var.prefix}-stream-processor"
  role          = aws_iam_role.lambda_role.arn
  runtime       = "nodejs22.x"

  filename = "${path.module}/stream_processor.zip"
  handler  = "index.handler"
  publish  = true

  environment {
    variables = {
      WEBSOCKET_ENDPOINT   = aws_apigatewayv2_stage.ws_stage.invoke_url
      CONNECTIONS_TABLE    = aws_dynamodb_table.connections.name
      WORKFLOW_TABLE       = aws_dynamodb_table.workflow_status.name
    }
  }
}

resource "aws_lambda_event_source_mapping" "stream_mapping" {
  event_source_arn  = aws_dynamodb_table.workflow_status.stream_arn
  function_name     = aws_lambda_function.ddb_stream_lambda.arn
  starting_position = "LATEST"
}
