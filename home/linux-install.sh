#!/bin/bash

# Improved Linux Installation Script for Dotfiles
# This script detects the Linux distribution and installs the required packages
# before initializing and applying the chezmoi dotfiles

set -e

echo "======================================================"
echo "      Dotfiles Installation Script for Linux"
echo "======================================================"

# Function for error handling
error_exit() {
    echo "ERROR: $1" >&2
    exit 1
}

# Check if running as root
if [ "$(id -u)" -eq 0 ]; then
    echo "WARNING: Running as root is not recommended. Consider running without sudo."
    read -p "Continue anyway? (y/N) " -n 1 -r
    echo
    if [[ ! $REPLY =~ ^[Yy]$ ]]; then
        exit 1
    fi
fi




# Function to detect package manager and install dependencies
install_dependencies() {
      echo "Installing chezmoi"
      if command -v curl &> /dev/null; then
          installer=$(curl -fsSL https://get.chezmoi.io/lb) || error_exit "Failed to download chezmoi installer"
          sh -c "$installer" -- -b "$HOME/.local/bin" || error_exit "Failed to install chezmoi"
          export PATH="$HOME/.local/bin:$PATH"
      else
          error_exit "curl is not installed. Please install curl manually and try again."
      fi
}

# Switch only the dotfiles HTTPS origin after a successful apply.
switch_git_remote() {
    local source_dir current_url ssh_url
    source_dir=$(chezmoi source-path) || error_exit "Could not find chezmoi source"
    current_url=$(git -C "$source_dir" config --local --get remote.origin.url) || return 0

    if [[ $current_url =~ ^https://(lnyousif@)?github\.com/lnyousif/dotfiles(\.git)?$ ]]; then
        ssh_url="git@github.com:lnyousif/dotfiles.git"
        git -C "$source_dir" remote set-url origin "$ssh_url" || error_exit "Failed to switch origin to SSH"
        echo "Origin remote switched to SSH: $ssh_url"
    fi
}

# Main installation process
main() {
    install_dependencies

    echo "Installing dotfiles with chezmoi..."


    # Initialize and apply chezmoi
    echo "Initializing chezmoi..."
    chezmoi init https://github.com/lnyousif/dotfiles.git --apply || error_exit "Failed to initialize and apply chezmoi"
    switch_git_remote

    echo "======================================================"
    echo "✅ Dotfiles setup complete!"
    echo "======================================================"
}

# Run the main function
main
