# Dev-image shell prompt: "user@host dir %" where dir is the current working
# directory's NAME (its basename, \W), not the full path.
# Sourced by /etc/profile (login shells: SSH and the HDMI/serial console).
# Only applied for interactive bash (root's shell); other shells keep the
# default prompt. Colors: green user@host, blue directory.
#
# \W = basename of the cwd (use \w for the full path). % is just the prompt
# character (bash treats it literally).
#
# The host field is this board's own name (S32devname), not bash's \h: the system
# hostname is "seedsigner-os" on every image, so \h cannot tell two boards apart
# in a terminal. Expanded once at source time -- \h would be re-evaluated per
# prompt, but the name does not change within a boot.
if [ -n "$BASH_VERSION" ] && [ -n "$PS1" ]; then
	_ss_devname=$(cat /etc/seedsigner-devname 2>/dev/null || hostname)
	PS1='\[\e[1;32m\]\u@'"${_ss_devname}"'\[\e[0m\] \[\e[1;34m\]\W\[\e[0m\] % '
	unset _ss_devname
fi
