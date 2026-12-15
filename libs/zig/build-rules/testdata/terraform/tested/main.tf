variable "name" {
  type = string
}

locals {
  message = "hello ${var.name}"
}

resource "terraform_data" "greeting" {
  input = local.message
}

output "message" {
  value = local.message
}
