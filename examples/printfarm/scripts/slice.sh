#!/usr/bin/env bash
#---------------------------------------------------------------------#
# slice.sh — turn the resolved part into gcode (REVERSIBLE).           #
# Writing a file is reversible, so this step needs no actuation guard.  #
#---------------------------------------------------------------------#
set -euo pipefail
TICKET="${RALPHCLIP_TICKET_ID:-unknown}"

mkdir -p out

#### INTEGRATION SEAM — replace with your slicer CLI #################
# e.g. prusa-slicer / bambu-studio CLI: STL + profile -> gcode
echo "; sliced job for ticket ${TICKET}" > "out/${TICKET}.gcode"
#####################################################################

echo "Sliced -> out/${TICKET}.gcode"
echo "<promise>COMPLETE</promise>"
