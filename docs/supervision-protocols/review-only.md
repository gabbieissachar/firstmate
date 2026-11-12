Mode: review-only posture (config/review-only).

This home supervises nothing.
A session here takes the lock, shows the open and held items, and answers the captain; it never runs fleet supervision.
1. Read the REVIEW section of this digest once: needs-you calls first, then work in flight, queued work, and parked items with their dates, each with its latest status line.
2. Do not arm, re-arm, or repair a watcher, supervision host, daemon, or Stop-hook cycle, and do not drain the wake queue.
   Queued wakes stay durable and are not this session's work.
3. Do not relaunch or restart any leader, worker, or scout, and do not nudge, chase, or relay on anyone's behalf.
4. A captain answer given in this session still works through the ordinary commands: `bin/fm-captain-hold.sh answer` for a held call and `bin/fm-send.sh` for a worker steer.
5. Ending a turn with work in flight is expected here; the turn-end guard stands down.
6. `bin/fm-review-only.sh off` ends the posture; the next session start then runs ordinary supervision.
