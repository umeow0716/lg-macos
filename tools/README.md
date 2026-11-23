# Guest test tools

Build in the guest with the Command Line Tools:

    clang -fobjc-arc -framework Cocoa -framework QuartzCore counter.m -o counter
    clang -framework ApplicationServices scroll.m -o scroll
    clang -fobjc-arc -framework Metal -framework Foundation synctest.m -o synctest

- `counter [secs]`: draws a 16-bit frame counter as 8x8 blocks in the bottom-left
  screen corner. With `sck:stamp=yes` the host decodes it from every captured
  frame and logs when the captured content goes backwards.
- `scroll [secs]`: fast up/down wheel scrolling at the screen centre.
- `synctest [iters] [mode]`: cross-queue Metal ordering test (mode 0 MTLEvent,
  1 MTLSharedEvent, 2 same queue, 3 CPU wait, 5 signal in its own command
  buffer); prints how many reads saw older data than the awaited one.
