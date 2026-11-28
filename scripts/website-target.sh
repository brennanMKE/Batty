# website-target.sh — sourced, not run. The one place the website deploy
# target lives; sourced by deploy-website.sh and preflight.sh.
#
# `photon` is an ~/.ssh/config alias. website/README.md "Deployment" names
# the same target; keep it in step.

BATTY_WEBSITE_HOST=photon
BATTY_WEBSITE_PATH=/var/www/vhosts/batty.sstools.co
