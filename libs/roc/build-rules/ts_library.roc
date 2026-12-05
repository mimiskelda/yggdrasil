app [declared_providers, rule] { pf: platform "platform/main.roc" }

import pf.Rule exposing [Input, Output]
import pf.Target

declared_providers = ["DefaultInfo"]

rule : Input -> Try(Output, Str)
rule = |input| Ok(Target.source_group(input))
