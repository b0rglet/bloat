{
  description = "Source-only reproducible Bloat Matrix native library";
  inputs.dnix.url = "github:cypherstack/dnix/2fd2ed73b9037fe11436f2cde832d7e28d672fa9";
  outputs = { self, dnix, ... }: dnix.lib.package {
    src = self;
    config = ./dnix.json;
  };
}
