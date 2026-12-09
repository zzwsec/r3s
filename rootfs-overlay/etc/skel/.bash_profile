# Load the system profile
if [ -f /etc/profile ]; then
    . /etc/profile
fi

# Load the Bash configuration for login shells
if [ -f "$HOME/.bashrc" ]; then
    . "$HOME/.bashrc"
fi
