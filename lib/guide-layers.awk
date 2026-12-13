# Guide layers: awk -v nostack="$PIPE_NO_STACK" -f lib/guide-layers.awk <file>
# A team with the FxA stack gets the fxa-stack regions. A team without it (nostack=1) gets the
# no-stack regions in their place. The marker lines never reach the output.
/^<!-- (fxa-stack|no-stack):end -->$/ { skip = 0; next }
/^<!-- fxa-stack:start -->$/ { skip = (nostack == 1); next }
/^<!-- no-stack:start -->$/ { skip = (nostack != 1); next }
!skip
