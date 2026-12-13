# Same environment for the entrypoint, `agentbox shell` and every agent.
export HOME=/home/dev
export NPM_CONFIG_PREFIX="$HOME/.npm-global"
export PATH="$HOME/.local/bin:$NPM_CONFIG_PREFIX/bin:$PATH"
# Xwayland on the headless sway (entrypoint), drawn on the 6700 XT.
export DISPLAY=:0
export XDG_RUNTIME_DIR=/tmp/xdg
