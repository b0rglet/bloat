# Fallible push-rule evaluation

The source is ruma-common 0.20.2. The Cargo archive SHA-256 is
`5b496f80bc1cca375294fba5170bfb5d00f0de0ed655675dc72fa782643f54ea`.

A raw Matrix event may exceed the JSON representation used by the push-rule
evaluator. Returning no matching rule for that event allows the rest of sync
to finish. Ordinary evaluation and the existing public constructor retain their
interfaces.
