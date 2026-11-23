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

/* Direct input over LGMP, ported from the Windows IDD
 * (idd/LGIdd/transport/lgmp/CLGMPInputTransport.cpp and the owner rules of
 * CInputHub). Here the host application is the LGMP host, so the transport
 * lives in it, and a single worker thread does everything: binding a stream to
 * each client, draining their messages, the owner lease and the status
 * queue. The guest side is the platform's inputSink. */

#include "input.h"
#include "interface/inputsink.h"

#include "common/debug.h"
#include "common/thread.h"
#include "common/time.h"

#include <lgmp/stream.h>
#include <LGProtocol/KVMFRInput.h>
#include <LGProtocol/LGMPConfig.h>

#include <stdatomic.h>
#include <string.h>

#define OWNER_LEASE_MS   500
#define DRAIN_LIMIT      256
#define LOG_INTERVAL_MS  5000
/* The IDD polls every 1 ms at most; while nobody owns input, a claim can wait
 * a little, and with no client at all there is nothing to wait for. */
#define UNOWNED_WAIT_US  10000
#define NO_CLIENT_WAIT_US 100000
/* Client list and status upkeep read a fair amount of (uncached) shared
 * memory; between messages do it at this period rather than every poll. */
#define UPKEEP_MS        50

#define MAX_SPLIT_REPORTS 4
#define MAX_MOUSE_DELTA   (INT16_MAX * MAX_SPLIT_REPORTS)
#define MIN_MOUSE_DELTA   (INT16_MIN * MAX_SPLIT_REPORTS)
#define MAX_MOUSE_WHEEL   (INT8_MAX * MAX_SPLIT_REPORTS)
#define MIN_MOUSE_WHEEL   (-INT8_MAX * MAX_SPLIT_REPORTS)

static const struct LGMPQueueConfig INPUT_QUEUE_CONFIG =
{
  .queueID     = LGMP_Q_INPUT,
  .numMessages = LGMP_Q_INPUT_LEN,
  .subTimeout  = 1000
};

struct Endpoint
{
  PLGMPHostStream             stream;
  struct LGMPStreamDescriptor descriptor;
  uint32_t                    clientID;
  uint32_t                    epoch;
  bool                        draining;
};

static struct
{
  PLGMPHostQueue  queue;
  PLGMPMemory     statusMemory[LGMP_Q_INPUT_LEN];
  struct Endpoint endpoint[KVMFR_INPUT_STREAM_ENDPOINT_COUNT];
  unsigned        drainCursor;
  uint32_t        streamGeneration;
  uint32_t        endpointGeneration;
  uint32_t        statusSerial;
  bool            statusDirty;

  bool            sinkReady;
  uint64_t        sinkState;
  bool            ledsValid;
  uint8_t         leds;

  uint32_t        ownerClientID;
  uint32_t        ownerGeneration;
  uint32_t        ownerSequence;
  uint64_t        ownerDeadline;

  LGThread      * thread;
  atomic_bool     running;

  struct
  {
    uint64_t lastLog;
    uint64_t messages, reports, malformed, sequence, nonOwner, failures,
             claims, releases;
  }
  stats;
}
in = { 0 };

static uint32_t seqNext(uint32_t value)
{
  return value + 1 ? value + 1 : 1;
}

static uint64_t nowMS(void)
{
  return nanotime() / 1000000ULL;
}

static bool isZero(const void * data, size_t size)
{
  const uint8_t * byte = data;
  for (size_t i = 0; i < size; ++i)
    if (byte[i])
      return false;
  return true;
}

bool input_setup(PLGMPHost host)
{
  LGMP_STATUS status = lgmpHostQueueNew(host, INPUT_QUEUE_CONFIG, &in.queue);
  if (status != LGMP_OK)
  {
    DEBUG_ERROR("lgmpHostQueueNew Failed (Input): %s", lgmpStatusString(status));
    return false;
  }

  const struct LGMPStreamConfig streamConfig =
  {
    .direction = LGMP_STREAM_CLIENT_TO_HOST,
    .policy    = LGMP_STREAM_RELIABLE_FIFO,
    .slotCount = KVMFR_INPUT_STREAM_SLOT_COUNT,
    .slotSize  = KVMFR_INPUT_STREAM_SLOT_SIZE,
  };
  for (unsigned i = 0; i < KVMFR_INPUT_STREAM_ENDPOINT_COUNT; ++i)
  {
    struct Endpoint * ep = &in.endpoint[i];
    status = lgmpHostStreamNew(host, streamConfig, &ep->stream);
    if (status != LGMP_OK)
    {
      DEBUG_ERROR("lgmpHostStreamNew Failed (Input): %s",
          lgmpStatusString(status));
      input_shutdown();
      return false;
    }
    lgmpHostStreamGetDescriptor(ep->stream, &ep->descriptor);
  }
  in.streamGeneration = seqNext(in.streamGeneration);

  for (unsigned i = 0; i < LGMP_Q_INPUT_LEN; ++i)
  {
    status = lgmpHostMemAlloc(host, sizeof(KVMFRInputStatus),
        &in.statusMemory[i]);
    if (status != LGMP_OK)
    {
      DEBUG_ERROR("lgmpHostMemAlloc Failed (Input Status): %s",
          lgmpStatusString(status));
      input_shutdown();
      return false;
    }
    memset(lgmpHostMemPtr(in.statusMemory[i]), 0, sizeof(KVMFRInputStatus));
  }

  in.statusDirty = true;
  return true;
}

/* ---- owner ---- */

static void releaseOwner(bool reset)
{
  if (!in.ownerClientID)
    return;
  if (reset && in.sinkReady && !inputSink_reset())
    in.sinkReady = false;
  in.ownerClientID   = 0;
  in.ownerGeneration = 0;
  in.ownerSequence   = 0;
  in.ownerDeadline   = 0;
  in.statusDirty     = true;
  ++in.stats.releases;
}

static void renewLease(void)
{
  in.ownerDeadline = nowMS() + OWNER_LEASE_MS;
}

/* The sink's own state: device presence, recreation and LEDs. */
static void refreshSink(void)
{
  const uint64_t state = inputSink_state();
  if (state != in.sinkState)
  {
    in.sinkState          = state;
    in.sinkReady          = state != 0;
    in.endpointGeneration = seqNext(in.endpointGeneration);
    in.statusDirty        = true;
    if (in.ownerClientID)
    {
      in.ownerClientID = 0;
      ++in.stats.releases;
    }
  }

  uint8_t leds = 0;
  const bool valid = in.sinkReady && inputSink_keyboardLEDs(&leds);
  if (valid != in.ledsValid || (valid && leds != in.leds))
  {
    in.ledsValid   = valid;
    in.leds        = leds;
    in.statusDirty = true;
  }
}

static void checkOwner(void)
{
  if (!in.ownerClientID)
    return;

  bool found = false, retiring = false;
  for (unsigned i = 0; i < KVMFR_INPUT_STREAM_ENDPOINT_COUNT; ++i)
    if (in.endpoint[i].clientID == in.ownerClientID)
    {
      found    = true;
      retiring = in.endpoint[i].draining;
      break;
    }

  if (!found || retiring || !in.sinkReady || nowMS() >= in.ownerDeadline)
    releaseOwner(true);
}

/* ---- streams ---- */

static bool reconcileStreams(void)
{
  uint32_t ids[32] = { 0 };
  unsigned count = 0;
  LGMP_STATUS status = lgmpHostGetClientIDs(in.queue, ids, &count);
  if (status != LGMP_OK)
  {
    DEBUG_ERROR("lgmpHostGetClientIDs Failed (Input): %s",
        lgmpStatusString(status));
    return false;
  }

  bool changed = false;
  for (unsigned i = 0; i < KVMFR_INPUT_STREAM_ENDPOINT_COUNT; ++i)
  {
    struct Endpoint * ep = &in.endpoint[i];
    if (!ep->clientID)
      continue;

    bool active = false;
    for (unsigned c = 0; c < count; ++c)
      if (ids[c] == ep->clientID)
      {
        active = true;
        break;
      }
    if (active && !ep->draining)
      continue;

    if (!ep->draining)
    {
      ep->draining = true;
      changed      = true;
    }

    status = lgmpHostStreamUnbind(ep->stream);
    // a vanished peer may have left an active reservation: keep draining
    if (status == LGMP_ERR_STREAM_BUSY)
      continue;
    if (status != LGMP_OK && status != LGMP_ERR_STREAM_UNBOUND)
    {
      DEBUG_ERROR("lgmpHostStreamUnbind Failed (Input): %s",
          lgmpStatusString(status));
      return false;
    }
    ep->clientID = 0;
    ep->epoch    = 0;
    ep->draining = false;
    changed      = true;
  }

  for (unsigned c = 0; c < count; ++c)
  {
    bool bound = false;
    struct Endpoint * slot = NULL;
    for (unsigned i = 0; i < KVMFR_INPUT_STREAM_ENDPOINT_COUNT; ++i)
    {
      if (in.endpoint[i].clientID == ids[c])
        bound = true;
      else if (!in.endpoint[i].clientID && !slot)
        slot = &in.endpoint[i];
    }
    if (bound || !slot)
      continue;

    uint32_t epoch = 0;
    status = lgmpHostStreamBind(slot->stream, ids[c], &epoch);
    if (status != LGMP_OK)
    {
      DEBUG_ERROR("lgmpHostStreamBind Failed (Input client %u): %s",
          ids[c], lgmpStatusString(status));
      return false;
    }
    slot->clientID = ids[c];
    slot->epoch    = epoch;
    slot->draining = false;
    changed        = true;
  }

  if (changed)
  {
    in.streamGeneration = seqNext(in.streamGeneration);
    in.statusDirty      = true;
  }
  return true;
}

static void resetStreams(void)
{
  for (unsigned i = 0; i < KVMFR_INPUT_STREAM_ENDPOINT_COUNT; ++i)
  {
    struct Endpoint * ep = &in.endpoint[i];
    if (!ep->clientID)
      continue;
    if (lgmpHostStreamUnbind(ep->stream) != LGMP_OK)
      lgmpHostStreamForceUnbind(ep->stream);
    ep->clientID = 0;
    ep->epoch    = 0;
    ep->draining = false;
  }
  in.streamGeneration = seqNext(in.streamGeneration);
}

/* ---- status ---- */

static bool publishStatus(void)
{
  if (lgmpHostQueueNewSubs(in.queue))
    in.statusDirty = true;
  if (!in.statusDirty || !lgmpHostQueueHasSubs(in.queue))
    return true;

  PLGMPMemory memory = NULL;
  for (unsigned i = 0; i < LGMP_Q_INPUT_LEN; ++i)
    if (!lgmpHostQueuePayloadPending(in.queue, in.statusMemory[i]))
    {
      memory = in.statusMemory[i];
      break;
    }
  if (!memory)
    return true;

  KVMFRInputStatus status = { 0 };
  status.version = KVMFR_INPUT_VERSION;
  if (in.sinkReady)
  {
    status.capabilities = KVMFR_INPUT_CAP_MOUSE_RELATIVE |
      KVMFR_INPUT_CAP_MOUSE_ABSOLUTE | KVMFR_INPUT_CAP_KEYBOARD;
    status.flags = KVMFR_INPUT_STATUS_AVAILABLE;
    if (in.ledsValid)
    {
      status.flags       |= KVMFR_INPUT_STATUS_KEYBOARD_LEDS_VALID;
      status.keyboardLEDs = in.leds;
    }
  }
  if (in.ownerClientID)
  {
    status.flags          |= KVMFR_INPUT_STATUS_HAS_OWNER;
    status.ownerClientID   = in.ownerClientID;
    status.ownerGeneration = in.ownerGeneration;
  }
  status.generation          = in.endpointGeneration;
  status.lease               = OWNER_LEASE_MS;
  status.maxButtons          = KVMFR_INPUT_MOUSE_BUTTON_COUNT;
  status.streamVersion       = KVMFR_INPUT_STREAM_VERSION;
  status.streamEndpointCount = KVMFR_INPUT_STREAM_ENDPOINT_COUNT;
  status.streamGeneration    = in.streamGeneration;
  for (unsigned i = 0; i < KVMFR_INPUT_STREAM_ENDPOINT_COUNT; ++i)
  {
    const struct Endpoint * ep = &in.endpoint[i];
    KVMFRInputStreamEndpoint * out = &status.streamEndpoint[i];
    out->stream.magic      = ep->descriptor.magic;
    out->stream.version    = ep->descriptor.version;
    out->stream.size       = ep->descriptor.size;
    out->stream.offset     = ep->descriptor.offset;
    out->stream.regionSize = ep->descriptor.regionSize;
    out->stream.direction  = ep->descriptor.direction;
    out->stream.policy     = ep->descriptor.policy;
    out->stream.slotCount  = ep->descriptor.slotCount;
    out->stream.slotSize   = ep->descriptor.slotSize;
    out->flags             = KVMFR_INPUT_STREAM_ENDPOINT_AVAILABLE;
    if (ep->clientID && !ep->draining)
    {
      out->boundClientID     = ep->clientID;
      out->bindingGeneration = ep->epoch;
      out->flags            |= KVMFR_INPUT_STREAM_ENDPOINT_BOUND;
    }
  }
  memcpy(lgmpHostMemPtr(memory), &status, sizeof(status));

  const uint32_t serial = seqNext(in.statusSerial);
  const LGMP_STATUS result = lgmpHostQueuePost(in.queue, serial, memory);
  if (result == LGMP_OK)
  {
    in.statusSerial = serial;
    in.statusDirty  = false;
  }
  else if (result != LGMP_ERR_QUEUE_FULL)
  {
    DEBUG_WARN("lgmpHostQueuePost Failed (Input Status): %s",
        lgmpStatusString(result));
    return false;
  }
  return true;
}

/* ---- messages ---- */

static bool validPayload(const KVMFRInputMessage * m)
{
  switch (m->type)
  {
    case KVMFR_INPUT_MESSAGE_CLAIM:
    case KVMFR_INPUT_MESSAGE_RELEASE:
    case KVMFR_INPUT_MESSAGE_KEEPALIVE:
    case KVMFR_INPUT_MESSAGE_RESET:
      return isZero(&m->payload, sizeof(m->payload));

    case KVMFR_INPUT_MESSAGE_MOUSE_RELATIVE:
    {
      const KVMFRInputMouseRelative * r = &m->payload.mouseRelative;
      return r->deltaX >= MIN_MOUSE_DELTA && r->deltaX <= MAX_MOUSE_DELTA &&
        r->deltaY >= MIN_MOUSE_DELTA && r->deltaY <= MAX_MOUSE_DELTA &&
        r->wheel >= MIN_MOUSE_WHEEL && r->wheel <= MAX_MOUSE_WHEEL;
    }

    case KVMFR_INPUT_MESSAGE_MOUSE_ABSOLUTE:
    {
      const KVMFRInputMouseAbsolute * a = &m->payload.mouseAbsolute;
      return a->x <= KVMFR_INPUT_MOUSE_ABSOLUTE_MAX &&
        a->y <= KVMFR_INPUT_MOUSE_ABSOLUTE_MAX &&
        a->wheel >= MIN_MOUSE_WHEEL && a->wheel <= MAX_MOUSE_WHEEL &&
        !a->reserved;
    }

    case KVMFR_INPUT_MESSAGE_KEYBOARD:
    {
      const KVMFRInputKeyboard * k = &m->payload.keyboard;
      if (!isZero(k->reserved, sizeof(k->reserved)))
        return false;
      for (unsigned i = 0; i < KVMFR_INPUT_KEYBOARD_KEY_COUNT; ++i)
        if (k->keys[i] > KVMFR_INPUT_KEYBOARD_USAGE_MAX)
          return false;
      return true;
    }

    default:
      return false;
  }
}

static void processMessage(uint32_t clientID, const KVMFRInputMessage * m)
{
  const bool owner = in.ownerClientID == clientID &&
    in.ownerGeneration == m->generation;

  if (!m->generation || !m->sequence || m->reserved || !validPayload(m))
  {
    ++in.stats.malformed;
    if (owner)
      releaseOwner(true);
    return;
  }

  if (m->type == KVMFR_INPUT_MESSAGE_CLAIM)
  {
    if (in.ownerClientID)
    {
      if (!owner)
        ++in.stats.nonOwner;
      else if (!(m->sequence == 1 && in.ownerSequence == 1))
      {
        ++in.stats.sequence;
        releaseOwner(true);
      }
      return;
    }

    if (m->sequence != 1)
    {
      ++in.stats.sequence;
      return;
    }
    // a new owner starts from a clean device
    if (!in.sinkReady || !inputSink_reset())
    {
      ++in.stats.failures;
      return;
    }
    in.ownerClientID   = clientID;
    in.ownerGeneration = m->generation;
    in.ownerSequence   = m->sequence;
    in.statusDirty     = true;
    renewLease();
    ++in.stats.claims;
    return;
  }

  if (!owner)
  {
    ++in.stats.nonOwner;
    return;
  }

  if (m->sequence != seqNext(in.ownerSequence))
  {
    ++in.stats.sequence;
    releaseOwner(true);
    return;
  }

  bool ok;
  switch (m->type)
  {
    case KVMFR_INPUT_MESSAGE_RELEASE:
      releaseOwner(true);
      return;

    case KVMFR_INPUT_MESSAGE_KEEPALIVE:
      ok = in.sinkReady;
      break;

    case KVMFR_INPUT_MESSAGE_RESET:
      ok = in.sinkReady && inputSink_reset();
      break;

    case KVMFR_INPUT_MESSAGE_MOUSE_RELATIVE:
      ++in.stats.reports;
      ok = in.sinkReady && inputSink_mouseRelative(
          m->payload.mouseRelative.deltaX, m->payload.mouseRelative.deltaY,
          m->payload.mouseRelative.wheel, m->payload.mouseRelative.buttons);
      break;

    case KVMFR_INPUT_MESSAGE_MOUSE_ABSOLUTE:
      ++in.stats.reports;
      ok = in.sinkReady && inputSink_mouseAbsolute(
          m->payload.mouseAbsolute.x, m->payload.mouseAbsolute.y,
          m->payload.mouseAbsolute.wheel, m->payload.mouseAbsolute.buttons);
      break;

    case KVMFR_INPUT_MESSAGE_KEYBOARD:
      ++in.stats.reports;
      ok = in.sinkReady && inputSink_keyboard(
          m->payload.keyboard.modifiers, m->payload.keyboard.keys);
      break;

    default:
      ok = false;
      break;
  }

  if (!ok)
  {
    ++in.stats.failures;
    releaseOwner(true);
    return;
  }

  in.ownerSequence = m->sequence;
  renewLease();
}

static bool drainStreams(bool * received)
{
  *received = false;
  for (unsigned count = 0; count < DRAIN_LIMIT; ++count)
  {
    struct Endpoint * selected = NULL;
    LGMPStreamBuffer buffer = { 0 };
    for (unsigned scanned = 0; scanned < KVMFR_INPUT_STREAM_ENDPOINT_COUNT;
        ++scanned)
    {
      const unsigned index = (in.drainCursor + scanned) %
        KVMFR_INPUT_STREAM_ENDPOINT_COUNT;
      struct Endpoint * ep = &in.endpoint[index];
      if (!ep->clientID)
        continue;

      const LGMP_STATUS status = lgmpHostStreamReadPeek(ep->stream, &buffer);
      if (status == LGMP_ERR_STREAM_EMPTY || status == LGMP_ERR_STREAM_UNBOUND)
        continue;
      if (status != LGMP_OK)
      {
        DEBUG_ERROR("lgmpHostStreamReadPeek Failed (Input): %s",
            lgmpStatusString(status));
        return false;
      }
      selected       = ep;
      in.drainCursor = (index + 1) % KVMFR_INPUT_STREAM_ENDPOINT_COUNT;
      break;
    }

    if (!selected)
      break;

    *received = true;
    ++in.stats.messages;
    // records of a retiring binding are consumed only to finish its unbind
    if (!selected->draining)
    {
      if (buffer.size != sizeof(KVMFRInputMessage))
      {
        ++in.stats.malformed;
        if (selected->clientID == in.ownerClientID)
          releaseOwner(true);
      }
      else
      {
        KVMFRInputMessage message;
        memcpy(&message, buffer.data, sizeof(message));
        processMessage(selected->clientID, &message);
      }
    }

    const LGMP_STATUS status = lgmpHostStreamReadRelease(selected->stream,
        &buffer);
    if (status != LGMP_OK)
    {
      DEBUG_ERROR("lgmpHostStreamReadRelease Failed (Input): %s",
          lgmpStatusString(status));
      return false;
    }
  }
  return true;
}

static void logStats(uint64_t now)
{
  if (now - in.stats.lastLog < LOG_INTERVAL_MS)
    return;
  if (in.stats.claims || in.stats.releases || in.stats.malformed ||
      in.stats.sequence || in.stats.failures)
    DEBUG_INFO("Input: %llu msgs, %llu reports, %llu claims, %llu releases, "
        "%llu malformed, %llu sequence, %llu non-owner, %llu failures",
        (unsigned long long)in.stats.messages,
        (unsigned long long)in.stats.reports,
        (unsigned long long)in.stats.claims,
        (unsigned long long)in.stats.releases,
        (unsigned long long)in.stats.malformed,
        (unsigned long long)in.stats.sequence,
        (unsigned long long)in.stats.nonOwner,
        (unsigned long long)in.stats.failures);
  memset(&in.stats, 0, sizeof(in.stats));
  in.stats.lastLog = now;
}

static int inputThread(void * opaque)
{
  (void)opaque;
  LGMPStreamPollState poll;
  lgmpStreamPollInit(&poll, (struct LGMPStreamPollConfig)
      { .spinCount = 64, .minWaitUs = 25, .maxWaitUs = 1000 });

  in.stats.lastLog = nowMS();
  uint64_t nextUpkeep = 0;
  while (atomic_load(&in.running))
  {
    const uint64_t now = nowMS();
    const bool upkeep = now >= nextUpkeep;
    if (upkeep)
    {
      nextUpkeep = now + UPKEEP_MS;
      refreshSink();
      if (!reconcileStreams())
        break;
      logStats(now);
    }
    checkOwner();

    bool received;
    if (!drainStreams(&received) ||
        ((upkeep || in.statusDirty) && !publishStatus()))
      break;
    if (received)
      lgmpStreamPollActivity(&poll);

    uint32_t waitUs = lgmpStreamPollIdle(&poll);
    if (!waitUs)
      continue;
    if (!lgmpHostQueueHasSubs(in.queue))
      waitUs = NO_CLIENT_WAIT_US;
    else if (!in.ownerClientID && waitUs < UNOWNED_WAIT_US)
      waitUs = UNOWNED_WAIT_US;
    nsleep((uint64_t)waitUs * 1000ULL);
  }

  if (atomic_load(&in.running))
    DEBUG_ERROR("Direct input stopped");
  releaseOwner(true);
  in.sinkReady   = false;
  in.statusDirty = true;
  publishStatus();
  return 0;
}

bool input_start(void)
{
  if (!in.queue || in.thread)
    return in.thread != NULL;

  in.endpointGeneration = seqNext(in.endpointGeneration);
  in.sinkState          = 0;
  in.statusDirty        = true;
  atomic_store(&in.running, true);
  if (!lgCreateThread("InputThread", inputThread, NULL, &in.thread))
  {
    DEBUG_ERROR("Failed to create the input thread");
    atomic_store(&in.running, false);
    return false;
  }
  return true;
}

void input_shutdown(void)
{
  if (in.thread)
  {
    atomic_store(&in.running, false);
    lgJoinThread(in.thread, NULL);
    in.thread = NULL;
  }
  resetStreams();
  for (unsigned i = 0; i < LGMP_Q_INPUT_LEN; ++i)
    lgmpHostMemFree(&in.statusMemory[i]);
  for (unsigned i = 0; i < KVMFR_INPUT_STREAM_ENDPOINT_COUNT; ++i)
  {
    lgmpHostStreamFree(&in.endpoint[i].stream);
    memset(&in.endpoint[i], 0, sizeof(in.endpoint[i]));
  }
  in.queue         = NULL;
  in.drainCursor   = 0;
  in.ownerClientID = 0;
}
