module "label" {
  source  = "acme/label/null"
  version = "1.0.0"
  name    = "vendored"
}

output "id" {
  value = module.label.id
}
