/**
 * Looking Glass
 * Copyright © 2017-2026 The Looking Glass Authors
 * https://looking-glass.io
 *
 * This program is free software; you can redistribute it and/or modify it
 * under the terms of the GNU General Public License as published by the Free
 * Software Foundation; either version 2 of the License, or (at your option)
 * any later version.
 *
 * This program is distributed in the hope that it will be useful, but WITHOUT
 * ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or
 * FITNESS FOR A PARTICULAR PURPOSE. See the GNU General Public License for
 * more details.
 *
 * You should have received a copy of the GNU General Public License along
 * with this program; if not, write to the Free Software Foundation, Inc., 59
 * Temple Place, Suite 330, Boston, MA 02111-1307 USA
 */

#include "common/time.h"
#include "common/debug.h"
#include "common/thread.h"
#include "common/ll.h"

#include <errno.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

struct LGTimerState
{
  bool              running;
  struct LGThread * thread;
  struct ll       * timers;
};

struct LGTimer
{
  unsigned int   interval;
  uint64_t       next;     // CLOCK_UPTIME_RAW ns of the next call
  LGTimerFn      fn;
  void         * udata;
};

static struct LGTimerState l_ts = { 0 };

// Sleep until the earliest timer is due instead of ticking every millisecond:
// the host's only timer runs every 10 ms, and a 1 ms tick woke the guest CPU
// a thousand times a second for nothing. New timers wait at most 10 ms.
static int timerFn(void * fn)
{
  struct LGTimer * timer;

  while(l_ts.running)
  {
    uint64_t now  = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    uint64_t wake = now + 10000000ULL;
    ll_lock(l_ts.timers);
    ll_forEachNL(l_ts.timers, item, timer)
    {
      if (now >= timer->next)
      {
        const uint64_t period = (uint64_t)timer->interval * 1000000ULL;
        timer->next += period;
        if (timer->next <= now)
          timer->next = now + period;
        if (!timer->fn(timer->udata))
        {
          ll_removeNL(l_ts.timers, item);
          continue;
        }
      }
      if (timer->next < wake)
        wake = timer->next;
    }
    ll_unlock(l_ts.timers);

    now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (wake > now)
    {
      struct timespec rel = { (wake - now) / 1000000000ULL,
        (wake - now) % 1000000000ULL };
      while(nanosleep(&rel, &rel) != 0) {}
    }
  }

  return 0;
}

static inline bool setupTimerThread(void)
{
  if (l_ts.thread)
    return true;

  l_ts.timers  = ll_new();
  l_ts.running = true;
  if (!l_ts.timers)
  {
    DEBUG_ERROR("failed to create linked list");
    goto err;
  }

  if (!lgCreateThread("TimerThread", timerFn, NULL, &l_ts.thread))
  {
    DEBUG_ERROR("failed to create the timer thread");
    goto err_thread;
  }

  return true;

err_thread:
  ll_free(l_ts.timers);

err:
  return false;
}

static void destroyTimerThread(void)
{
  if (ll_count(l_ts.timers))
    return;

  l_ts.running = false;
  lgJoinThread(l_ts.thread, NULL);
  l_ts.thread = NULL;
}

bool lgCreateTimer(const unsigned int intervalMS, LGTimerFn fn,
    void * udata, LGTimer ** result)
{
  struct LGTimer * timer = malloc(sizeof(*timer));
  if (!timer)
  {
    DEBUG_ERROR("out of memory");
    return false;
  }

  timer->interval = intervalMS;
  timer->next     = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) +
    (uint64_t)intervalMS * 1000000ULL;
  timer->fn       = fn;
  timer->udata    = udata;

  if (!setupTimerThread())
  {
    DEBUG_ERROR("failed to setup the timer thread");
    goto err_thread;
  }

  ll_push(l_ts.timers, timer);
  *result = timer;
  return true;

err_thread:
  free(timer);
  return false;
}

void lgTimerSetInterval(LGTimer * timer, unsigned int intervalMS)
{
  if (timer->interval == intervalMS)
    return;
  timer->interval = intervalMS;
  timer->next     = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) +
    (uint64_t)intervalMS * 1000000ULL;
}

void lgTimerDestroy(LGTimer * timer)
{
  if (!l_ts.thread)
    return;

  ll_removeData(l_ts.timers, timer);
  free(timer);

  destroyTimerThread();
}
