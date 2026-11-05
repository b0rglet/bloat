{
  description = "Source-only reproducible Bloat Matrix native library";
  inputs.dnix.url = "github:cypherstack/dnix/e91763ef25d084b3a5cf271a0cfee69159b1f779";
  outputs = { self, dnix, ... }: dnix.lib.package {
    src = self;
    config = ./dnix.json;
  };
}
