# Keep commands from Home Manager available to interactive and noninteractive
# Zsh sessions, including shells launched by editors and desktop apps.
if [[ -d "$HOME/.nix-profile/bin" && ":$PATH:" != *":$HOME/.nix-profile/bin:"* ]]; then
  export PATH="$HOME/.nix-profile/bin:$PATH"
fi

if [[ -d "$HOME/.local/bin" && ":$PATH:" != *":$HOME/.local/bin:"* ]]; then
  export PATH="$HOME/.local/bin:$PATH"
fi

# Home Manager's Zsh module is deliberately off (this file and .zshrc are
# linked as plain files), so its session variables (EDITOR, VISUAL, and the
# glibc locale archive that Nix programs need outside NixOS) are loaded here.
# The script guards itself against being sourced twice.
if [[ -r "$HOME/.nix-profile/etc/profile.d/hm-session-vars.sh" ]]; then
  source "$HOME/.nix-profile/etc/profile.d/hm-session-vars.sh"
fi
