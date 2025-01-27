output "websocket_url" {
  description = "WebSocket connection URL"
  value       = "${aws_apigatewayv2_stage.ws_stage.invoke_url}"
}