# Report whether nixpkgs attribute names from this flake's pinned nixpkgs can
# be installed on every system the flake supports. Used by `pkg add` before it
# edits nix/packages.nix, so a package that only builds on the current host
# cannot break another host's configuration.
#
#   PKG_STATUS_FLAKE="path:$PWD" PKG_STATUS_NAMES="ripgrep python3Packages.requests" \
#     nix eval --json --impure --file nix/package-status.nix
#
# Result: { <name> = { <system> = status; }; }, where status is one of
# "ok", "missing", "not a package", "unsupported", "unfree", "broken" or
# "fails to evaluate". Inputs come from the environment (space-separated
# names) so no caller text is ever spliced into Nix code; --impure is needed
# for that and because a path: flake reference without a narHash is unlocked.
let
  flakeRef = builtins.getEnv "PKG_STATUS_FLAKE";
  names = builtins.getEnv "PKG_STATUS_NAMES";
  flake = builtins.getFlake flakeRef;
  lib = flake.inputs.nixpkgs.lib;
  systems = builtins.attrNames flake.packages;

  status = system: name:
    let
      pkgs = flake.inputs.nixpkgs.legacyPackages.${system};
      pkg = lib.attrByPath (lib.splitString "." name) null pkgs;
    in
    if pkg == null then "missing"
    else if !(lib.isDerivation pkg) then "not a package"
    else if !(lib.meta.availableOn pkgs.stdenv.hostPlatform pkg) then "unsupported"
    else if pkg.meta.unfree or false then "unfree"
    else if pkg.meta.broken or false then "broken"
    # Evaluation errors that meta does not explain, such as a dependency that
    # is unavailable on this system.
    else if !(builtins.tryEval pkg.drvPath).success then "fails to evaluate"
    else "ok";
in
assert flakeRef != "" || throw "PKG_STATUS_FLAKE is not set";
lib.genAttrs (lib.filter (name: name != "") (lib.splitString " " names))
  (name: lib.genAttrs systems (system: status system name))
