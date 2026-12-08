variable "name" {
  type = string
}

output "id" {
  value = "acme-${var.name}"
}
