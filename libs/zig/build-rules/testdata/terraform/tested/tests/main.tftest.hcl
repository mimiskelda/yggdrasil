run "greets" {
  command = plan

  variables {
    name = "test"
  }

  assert {
    condition     = output.message == "hello test"
    error_message = "the module greets by name"
  }

  assert {
    condition     = terraform_data.greeting.input == "hello test"
    error_message = "the greeting resource takes the message"
  }
}

run "helper" {
  command = plan

  module {
    source = "./tests/helper"
  }

  assert {
    condition     = output.message == "hello helper"
    error_message = "the helper module calls the module under test"
  }
}
