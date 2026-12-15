module "tested" {
  source = "../.."
  name   = "helper"
}

output "message" {
  value = module.tested.message
}
