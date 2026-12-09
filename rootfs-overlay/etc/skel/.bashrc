# Skip non-interactive shells
case $- in
    *i*) ;;
    *) return ;;
esac

export LANG=C.UTF-8
export EDITOR="vim"

HISTCONTROL=ignoreboth:erasedups
HISTSIZE=500
HISTFILESIZE=1000
shopt -s histappend

PS1='\[\033[01;31m\]\u\[\033[01;33m\]@\[\033[01;36m\]\h\[\033[00m\]:\[\033[01;33m\]\w\[\033[01;35m\]\$\[\033[00m\] '

alias yy='sed -E "/^[[:space:]]*#/d; /^[[:space:]]*$/d; s/[[:space:]]*#.*//"'
alias pp='sed -E "/^[[:space:]]*;/d; /^[[:space:]]*$/d; s/[[:space:]]*;.*//"'
alias ll='ls -lAh --color=auto --time-style=long-iso'
alias ls='ls -A --color=auto'
alias l='ls -A --color=auto'
alias la='ls -A --color=auto'

# Load Bash completion
if ! shopt -oq posix; then
    if [ -f /usr/share/bash-completion/bash_completion ]; then
        . /usr/share/bash-completion/bash_completion
    elif [ -f /etc/profile.d/bash_completion.sh ]; then
        . /etc/profile.d/bash_completion.sh
    fi
fi
