#!/bin/bash
# Appends a timestamped progress line to the sg_format log every 5 min until the format finishes.
LOG=/home/user/Documents/Grok_Automation/sas-format/sg_format-YXG65T3K.log
while systemctl is-active --quiet sg-format-YXG65T3K.service; do
  p=$(sg_requests --progress /dev/sg4 2>&1 | grep -o '[0-9.]*% done')
  echo "$(date '+%F %T %Z') progress: ${p:-unknown}" >> "$LOG"
  sleep 300
done
echo "$(date '+%F %T %Z') sg_format finished; unit result: $(systemctl show -p Result --value sg-format-YXG65T3K.service)" >> "$LOG"
sg_readcap -l /dev/sg4 2>&1 | sed "s/^/$(date '+%F %T %Z') readcap: /" >> "$LOG"
