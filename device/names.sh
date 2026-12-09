#!/bin/sh
# The one place the installed names live, so install and removal cannot disagree
# (a removal that deletes a different file than the install wrote leaves it behind).
KPS_RULE_NAME="98-kobo-private-stack.rules"
KPS_RULE_PATH="/etc/udev/rules.d/$KPS_RULE_NAME"
