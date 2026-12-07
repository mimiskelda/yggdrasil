variable "name" {
  type    = string
  default = "world"
}

module "greet" {
  source = "../modules/greet"
  name   = var.name
}

output "greeting" {
  value = module.greet.greeting
}
