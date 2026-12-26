# Where the automation Chrome windows go

So that you can watch an agent work, the automation Chrome windows are placed into fixed slots: three rows on each
portrait monitor, at most six slots. With no portrait monitor nothing is placed, and windows stay where Chrome put
them.

`bin/win-chrome-doctor` is read-only and reports each window's bounds, monitor and slot as one JSON object
(exit 0 all in place, 4 no window, 5 a window is off-screen or out of its slot).

The first window starts in slot 1 using the rectangle cached by the previous launch; after that the watcher
(`bin/win-chrome-watch`) places windows over CDP. Minimised or covered windows still take clicks, because Chrome is
started with background throttling turned off.

The frame inset used in the slot arithmetic was measured at 125% display scaling; other scaling factors may leave
small gaps or overlaps.
