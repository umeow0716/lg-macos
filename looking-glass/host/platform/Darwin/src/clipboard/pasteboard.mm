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

// The macOS clipboard endpoint: what LGIddHelper's CClipboardManager is to
// the Windows IDD, for the general pasteboard. It speaks the Helper side of
// the KVMFR clipboard records through CLGMPClipboardTransport.
//
// - Guest to client: a pasteboard change is offered (text, PNG/TIFF, JPEG);
//   a client REQUEST is answered from the pasteboard, in DATA chunks, as long
//   as the pasteboard still holds the offered content.
// - Client to guest: an OFFER is fetched right away (text plus one image
//   format) and written to the pasteboard in one go. Promised (lazy) data
//   would need a main-thread run loop, which the host does not run.
// - File lists are not offered and client files are not fetched.

#import <AppKit/AppKit.h>

#include "CLGMPClipboardTransport.h"

#include <condition_variable>
#include <deque>
#include <mutex>
#include <thread>
#include <vector>

extern "C" {
  #include "clipboard.h"
}

namespace
{
  constexpr uint32_t POLL_MS        = 100;
  // Polls an empty pasteboard must stay empty before the offer is withdrawn.
  constexpr unsigned EMPTY_POLLS    = 3;
  constexpr size_t   MAX_INBOX      = 64;
  constexpr uint64_t MAX_FETCH      = 256ull << 20;
  constexpr unsigned CHUNKS_PER_RUN = 64;

  KVMFRClipboardMessage NewRecord(KVMFRClipboardMessageType type,
    uint32_t generation)
  {
    KVMFRClipboardMessage record = {};
    record.version    = KVMFR_CLIPBOARD_VERSION;
    record.type       = type;
    record.generation = generation;
    return record;
  }

  NSData * ConvertImage(NSData * data, NSBitmapImageFileType type)
  {
    if (!data)
      return nil;
    NSBitmapImageRep * rep = [NSBitmapImageRep imageRepWithData:data];
    if (!rep)
      return nil;
    if (type == NSBitmapImageFileTypeTIFF)
      return [rep TIFFRepresentation];
    return [rep representationUsingType:type properties:@{}];
  }
}

class PasteboardEndpoint final : public IClipboardTarget
{
private:
  struct Inbound
  {
    KVMFRClipboardMessage record;
    std::vector<uint8_t>  data;
  };

  struct Outgoing
  {
    uint64_t transfer = 0;
    uint64_t clipboardGeneration = 0;
    KVMFRClipboardFormat format = KVMFR_CLIPBOARD_FORMAT_NONE;
    NSData * data = nil;
    uint64_t offset = 0;
    uint32_t sequence = 0;

    bool Active() const { return transfer != 0; }
    void Clear() { *this = {}; }
  };

  struct Fetch
  {
    uint64_t clipboardGeneration = 0;
    uint64_t transfer = 0;
    KVMFRClipboardFormat format = KVMFR_CLIPBOARD_FORMAT_NONE;
    std::vector<KVMFRClipboardFormat> remaining;
    std::vector<uint8_t> buffer;
    NSData * text = nil;
    NSData * image = nil;
    KVMFRClipboardFormat imageFormat = KVMFR_CLIPBOARD_FORMAT_NONE;

    bool Active() const { return clipboardGeneration != 0; }
    void Clear() { *this = {}; }
  };

  CLGMPClipboardTransport& m_transport;

  std::mutex m_inboxLock;
  std::condition_variable m_inboxCond;
  std::deque<Inbound> m_inbox;
  bool m_kick   = false;
  bool m_failed = false;
  bool m_stop   = false;
  std::thread m_thread;

  // Endpoint thread state.
  uint32_t m_generation = 0;
  uint64_t m_nextTransfer = 1;
  uint64_t m_localGeneration = 0;
  uint64_t m_offeredGeneration = 0;
  bool     m_offeredClear = false;
  NSInteger m_seenChangeCount = -1;
  NSInteger m_emptyChangeCount = -1;
  unsigned  m_emptyPolls = 0;
  NSInteger m_offeredChangeCount = -1;
  uint32_t m_offeredFormats = 0;
  NSInteger m_ownedChangeCount = -1;
  std::deque<KVMFRClipboardMessage> m_controls;
  bool m_blocked = false;
  Outgoing m_outgoing;
  Fetch m_fetch;

  void Thread();
  void Restart();
  void ResetState();
  void Process(Inbound& in);
  void HandleOffer(const KVMFRClipboardMessage& record);
  void HandleClear(const KVMFRClipboardMessage& record);
  void HandleRequest(const KVMFRClipboardMessage& record);
  void HandleCancel(const KVMFRClipboardMessage& record);
  void HandleData(const KVMFRClipboardMessage& record,
    const std::vector<uint8_t>& data);
  void NextFetch();
  void FinishFetch();
  void PollPasteboard(bool force);
  NSData * ReadFormat(KVMFRClipboardFormat format);
  void QueueControl(const KVMFRClipboardMessage& record);
  bool Flush();

public:
  explicit PasteboardEndpoint(CLGMPClipboardTransport& transport) :
    m_transport(transport) {}

  bool Start();
  void Stop();

  ClipboardChannelResult SendClipboard(
    const KVMFRClipboardMessage& record, const uint8_t * data) override
  {
    ClipboardChannelWrite write;
    write.record = record;
    write.data   = data;
    size_t accepted = 0;
    return SendClipboardBatch(&write, 1, accepted);
  }

  ClipboardChannelResult SendClipboardBatch(
    const ClipboardChannelWrite * records, size_t count,
    size_t& accepted) override
  {
    accepted = 0;
    {
      std::lock_guard<std::mutex> lock(m_inboxLock);
      for (; accepted < count; ++accepted)
      {
        if (m_inbox.size() >= MAX_INBOX)
          break;
        Inbound in;
        in.record = records[accepted].record;
        if (in.record.length && records[accepted].data)
        {
          const uint8_t * src =
            static_cast<const uint8_t *>(records[accepted].data);
          in.data.assign(src, src + in.record.length);
        }
        m_inbox.push_back(std::move(in));
      }
    }
    m_inboxCond.notify_one();
    return accepted == count ?
      ClipboardChannelResult::ACCEPTED : ClipboardChannelResult::BUSY;
  }

  void ClipboardReceiveReady() override
  {
    {
      std::lock_guard<std::mutex> lock(m_inboxLock);
      m_kick = true;
    }
    m_inboxCond.notify_one();
  }

  void ClipboardFailed() override
  {
    {
      std::lock_guard<std::mutex> lock(m_inboxLock);
      m_failed = true;
    }
    m_inboxCond.notify_one();
  }
};

bool PasteboardEndpoint::Start()
{
  m_stop = false;
  m_failed = false;
  if (!m_transport.Start(*this))
    return false;
  m_generation = 1;
  m_transport.ClipboardState(true, m_generation);
  m_thread = std::thread(&PasteboardEndpoint::Thread, this);
  return true;
}

void PasteboardEndpoint::Stop()
{
  {
    std::lock_guard<std::mutex> lock(m_inboxLock);
    m_stop = true;
  }
  m_inboxCond.notify_one();
  if (m_thread.joinable())
    m_thread.join();
  m_transport.Stop();
  std::lock_guard<std::mutex> lock(m_inboxLock);
  m_inbox.clear();
}

void PasteboardEndpoint::ResetState()
{
  m_controls.clear();
  m_blocked = false;
  m_outgoing.Clear();
  m_fetch.Clear();
  m_offeredGeneration = 0;
  m_offeredClear = false;
  m_offeredChangeCount = -1;
  m_offeredFormats = 0;
  m_seenChangeCount = -1;
  m_emptyChangeCount = -1;
  m_emptyPolls = 0;
}

void PasteboardEndpoint::Restart()
{
  DEBUG_WARN("Clipboard transport failed; restarting it");
  m_transport.Stop();
  {
    std::lock_guard<std::mutex> lock(m_inboxLock);
    m_inbox.clear();
    m_failed = false;
  }
  ResetState();
  if (!m_transport.Start(*this))
  {
    DEBUG_ERROR("Failed to restart the clipboard transport");
    return;
  }
  m_generation = Seq::Next(m_generation);
  m_transport.ClipboardState(true, m_generation);
}

void PasteboardEndpoint::QueueControl(const KVMFRClipboardMessage& record)
{
  m_controls.push_back(record);
}

// Sends queued controls, then outgoing data chunks, until the transport
// pushes back. Returns false when nothing could be sent this time.
bool PasteboardEndpoint::Flush()
{
  while (!m_controls.empty())
  {
    KVMFRClipboardMessage record = m_controls.front();
    record.generation = m_generation;
    const ClipboardChannelResult result =
      m_transport.SendClipboard(record, nullptr);
    if (result == ClipboardChannelResult::BUSY)
    {
      m_blocked = true;
      return false;
    }
    if (result == ClipboardChannelResult::FAILED)
      DEBUG_WARN("Clipboard record type %u dropped by the transport",
        record.type);
    m_controls.pop_front();
  }

  for (unsigned i = 0; i < CHUNKS_PER_RUN && m_outgoing.Active(); ++i)
  {
    const uint64_t total = m_outgoing.data.length;
    const uint64_t left  = total - m_outgoing.offset;
    // Representation data goes in 64 KiB chunks like the IDD Helper sends;
    // the client's desktop writers buffer one representation chunk at a
    // time and fail anything larger, even though a stream slot fits more.
    const uint32_t length = left > KVMFR_CLIPBOARD_REPRESENTATION_BYTES ?
      KVMFR_CLIPBOARD_REPRESENTATION_BYTES : (uint32_t)left;
    const bool first = m_outgoing.sequence == 0;
    const bool last  = m_outgoing.offset + length == total;

    KVMFRClipboardMessage chunk = NewRecord(KVMFR_CLIPBOARD_MESSAGE_DATA,
      m_generation);
    chunk.clipboardGeneration = m_outgoing.clipboardGeneration;
    chunk.transfer = m_outgoing.transfer;
    chunk.format   = m_outgoing.format;
    chunk.offset   = m_outgoing.offset;
    chunk.sequence = m_outgoing.sequence;
    chunk.length   = length;
    chunk.flags    = (first ? KVMFR_CLIPBOARD_FLAG_BEGIN : 0) |
                     (last  ? KVMFR_CLIPBOARD_FLAG_END   : 0);
    chunk.size     = (first || last) ? total : KVMFR_CLIPBOARD_SIZE_UNKNOWN;

    const uint8_t * bytes =
      static_cast<const uint8_t *>(m_outgoing.data.bytes) + m_outgoing.offset;
    const ClipboardChannelResult result =
      m_transport.SendClipboard(chunk, length ? bytes : nullptr);
    if (result == ClipboardChannelResult::BUSY)
    {
      m_blocked = true;
      return false;
    }
    if (result == ClipboardChannelResult::FAILED)
    {
      DEBUG_WARN("Clipboard data for transfer %llx rejected",
        (unsigned long long)m_outgoing.transfer);
      m_outgoing.Clear();
      break;
    }
    m_outgoing.offset += length;
    ++m_outgoing.sequence;
    if (last)
      m_outgoing.Clear();
  }
  m_blocked = false;
  return true;
}

NSData * PasteboardEndpoint::ReadFormat(KVMFRClipboardFormat format)
{
  NSPasteboard * pb = [NSPasteboard generalPasteboard];
  switch (format)
  {
    case KVMFR_CLIPBOARD_FORMAT_TEXT:
    {
      NSString * text = [pb stringForType:NSPasteboardTypeString];
      return text ? [text dataUsingEncoding:NSUTF8StringEncoding] : nil;
    }

    case KVMFR_CLIPBOARD_FORMAT_PNG:
    {
      NSData * png = [pb dataForType:NSPasteboardTypePNG];
      return png ? png : ConvertImage([pb dataForType:NSPasteboardTypeTIFF],
        NSBitmapImageFileTypePNG);
    }

    case KVMFR_CLIPBOARD_FORMAT_TIFF:
    {
      NSData * tiff = [pb dataForType:NSPasteboardTypeTIFF];
      return tiff ? tiff : ConvertImage([pb dataForType:NSPasteboardTypePNG],
        NSBitmapImageFileTypeTIFF);
    }

    case KVMFR_CLIPBOARD_FORMAT_JPEG:
      return [pb dataForType:@"public.jpeg"];

    default:
      return nil;
  }
}

void PasteboardEndpoint::PollPasteboard(bool force)
{
  NSPasteboard * pb = [NSPasteboard generalPasteboard];
  const NSInteger changeCount = pb.changeCount;
  if (!force && changeCount == m_seenChangeCount)
    return;
  m_seenChangeCount = changeCount;
  // Our own write of client data: the client already holds it.
  if (changeCount == m_ownedChangeCount)
    return;

  NSArray<NSPasteboardType> * types = pb.types;
  uint32_t formats = 0;
  if ([types containsObject:NSPasteboardTypeString])
    formats |= KVMFR_CLIPBOARD_FORMAT_MASK_TEXT;
  if ([types containsObject:NSPasteboardTypePNG] ||
      [types containsObject:NSPasteboardTypeTIFF])
    formats |= KVMFR_CLIPBOARD_FORMAT_MASK_PNG |
               KVMFR_CLIPBOARD_FORMAT_MASK_TIFF;
  if ([types containsObject:@"public.jpeg"])
    formats |= KVMFR_CLIPBOARD_FORMAT_MASK_JPEG;

  // A writer clears the pasteboard (bumping changeCount) and then fills it
  // under the same count, so an empty pasteboard may be mid-write: look
  // again on the next polls and withdraw the offer only if it stays empty.
  // Withdrawing early makes the client drop its desktop selection, which
  // clipboard managers then race to restore.
  if (!formats)
  {
    if (m_emptyChangeCount != changeCount)
    {
      m_emptyChangeCount = changeCount;
      m_emptyPolls = 0;
    }
    if (++m_emptyPolls < EMPTY_POLLS)
    {
      m_seenChangeCount = -1;
      return;
    }
  }

  // A transfer of the previous content can no longer be completed.
  if (m_outgoing.Active())
  {
    KVMFRClipboardMessage cancel = NewRecord(KVMFR_CLIPBOARD_MESSAGE_CANCEL,
      m_generation);
    cancel.clipboardGeneration = m_outgoing.clipboardGeneration;
    cancel.transfer = m_outgoing.transfer;
    cancel.format   = m_outgoing.format;
    cancel.token    = CLIPBOARD_ERROR_INVALID_DATA;
    m_outgoing.Clear();
    QueueControl(cancel);
  }

  if (!formats)
  {
    // Nothing the client can use; withdraw an earlier offer once.
    if (!m_offeredGeneration || m_offeredClear)
      return;
    const uint64_t generation = Seq::Inc(m_localGeneration);
    KVMFRClipboardMessage clear = NewRecord(KVMFR_CLIPBOARD_MESSAGE_CLEAR,
      m_generation);
    clear.clipboardGeneration = generation;
    m_offeredGeneration  = generation;
    m_offeredClear       = true;
    m_offeredChangeCount = changeCount;
    m_offeredFormats     = 0;
    QueueControl(clear);
    return;
  }

  const uint64_t generation = Seq::Inc(m_localGeneration);
  KVMFRClipboardMessage offer = NewRecord(KVMFR_CLIPBOARD_MESSAGE_OFFER,
    m_generation);
  offer.clipboardGeneration = generation;
  offer.token = formats;
  m_offeredGeneration  = generation;
  m_offeredClear       = false;
  m_offeredChangeCount = changeCount;
  m_offeredFormats     = formats;
  QueueControl(offer);
  DEBUG_INFO("Clipboard: offering guest pasteboard (formats 0x%x)", formats);
}

void PasteboardEndpoint::HandleRequest(const KVMFRClipboardMessage& record)
{
  NSPasteboard * pb = [NSPasteboard generalPasteboard];
  NSData * data = nil;
  if (record.clipboardGeneration == m_offeredGeneration && !m_offeredClear &&
      pb.changeCount == m_offeredChangeCount &&
      (m_offeredFormats & kvmfrClipboardFormatFlag(record.format)))
    data = ReadFormat(record.format);

  if (!data)
  {
    KVMFRClipboardMessage cancel = NewRecord(KVMFR_CLIPBOARD_MESSAGE_CANCEL,
      m_generation);
    cancel.clipboardGeneration = record.clipboardGeneration;
    cancel.transfer = record.transfer;
    cancel.format   = record.format;
    cancel.token    = CLIPBOARD_ERROR_INVALID_DATA;
    QueueControl(cancel);
    return;
  }

  m_outgoing.Clear();
  m_outgoing.transfer = record.transfer;
  m_outgoing.clipboardGeneration = record.clipboardGeneration;
  m_outgoing.format = record.format;
  m_outgoing.data = data;
}

void PasteboardEndpoint::NextFetch()
{
  m_fetch.transfer = 0;
  m_fetch.buffer.clear();
  if (m_fetch.remaining.empty())
  {
    FinishFetch();
    return;
  }

  m_fetch.format = m_fetch.remaining.front();
  m_fetch.remaining.erase(m_fetch.remaining.begin());
  m_fetch.transfer = KVMFR_CLIPBOARD_TRANSFER_HELPER | m_nextTransfer;
  m_nextTransfer = (m_nextTransfer + 1) & ~KVMFR_CLIPBOARD_TRANSFER_HELPER;
  if (!m_nextTransfer)
    m_nextTransfer = 1;

  KVMFRClipboardMessage request = NewRecord(KVMFR_CLIPBOARD_MESSAGE_REQUEST,
    m_generation);
  request.clipboardGeneration = m_fetch.clipboardGeneration;
  request.transfer = m_fetch.transfer;
  request.format   = m_fetch.format;
  QueueControl(request);
}

void PasteboardEndpoint::FinishFetch()
{
  NSData * text = m_fetch.text;
  NSData * image = m_fetch.image;
  const KVMFRClipboardFormat imageFormat = m_fetch.imageFormat;
  m_fetch.Clear();
  if (!text && !image)
    return;

  NSPasteboardItem * item = [[NSPasteboardItem alloc] init];
  if (text)
  {
    NSString * string = [[NSString alloc] initWithData:text
      encoding:NSUTF8StringEncoding];
    if (string)
      [item setString:string forType:NSPasteboardTypeString];
  }
  if (image)
  {
    NSData * png  = imageFormat == KVMFR_CLIPBOARD_FORMAT_PNG ? image :
      ConvertImage(image, NSBitmapImageFileTypePNG);
    NSData * tiff = imageFormat == KVMFR_CLIPBOARD_FORMAT_TIFF ? image :
      ConvertImage(image, NSBitmapImageFileTypeTIFF);
    if (png)
      [item setData:png forType:NSPasteboardTypePNG];
    if (tiff)
      [item setData:tiff forType:NSPasteboardTypeTIFF];
    if (imageFormat == KVMFR_CLIPBOARD_FORMAT_JPEG)
      [item setData:image forType:@"public.jpeg"];
  }
  if (!item.types.count)
    return;

  NSPasteboard * pb = [NSPasteboard generalPasteboard];
  [pb clearContents];
  if (![pb writeObjects:@[item]])
  {
    DEBUG_WARN("Clipboard: failed to write the client clipboard");
    return;
  }
  m_ownedChangeCount = pb.changeCount;
  m_seenChangeCount  = m_ownedChangeCount;
  DEBUG_INFO("Clipboard: client clipboard applied (text %lu, image %lu bytes)",
    (unsigned long)text.length, (unsigned long)image.length);
}

void PasteboardEndpoint::HandleOffer(const KVMFRClipboardMessage& record)
{
  // A replacement offer supersedes any fetch in progress; the transport has
  // already discarded the old transfer.
  m_fetch.Clear();
  m_fetch.clipboardGeneration = record.clipboardGeneration;
  const uint32_t formats = record.token;
  if (formats & KVMFR_CLIPBOARD_FORMAT_MASK_TEXT)
    m_fetch.remaining.push_back(KVMFR_CLIPBOARD_FORMAT_TEXT);
  if (formats & KVMFR_CLIPBOARD_FORMAT_MASK_PNG)
    m_fetch.remaining.push_back(KVMFR_CLIPBOARD_FORMAT_PNG);
  else if (formats & KVMFR_CLIPBOARD_FORMAT_MASK_TIFF)
    m_fetch.remaining.push_back(KVMFR_CLIPBOARD_FORMAT_TIFF);
  else if (formats & KVMFR_CLIPBOARD_FORMAT_MASK_JPEG)
    m_fetch.remaining.push_back(KVMFR_CLIPBOARD_FORMAT_JPEG);
  if (m_fetch.remaining.empty())
  {
    m_fetch.Clear();
    return;
  }
  NextFetch();
}

void PasteboardEndpoint::HandleClear(const KVMFRClipboardMessage& record)
{
  (void)record;
  m_fetch.Clear();
  NSPasteboard * pb = [NSPasteboard generalPasteboard];
  if (m_ownedChangeCount >= 0 && pb.changeCount == m_ownedChangeCount)
  {
    [pb clearContents];
    m_ownedChangeCount = pb.changeCount;
    m_seenChangeCount  = m_ownedChangeCount;
  }
}

void PasteboardEndpoint::HandleCancel(const KVMFRClipboardMessage& record)
{
  if (m_outgoing.Active() && record.transfer == m_outgoing.transfer)
    m_outgoing.Clear();
  if (m_fetch.Active() && record.transfer == m_fetch.transfer)
  {
    // The client could not supply this format; try the next one.
    if (record.token != CLIPBOARD_ERROR_DISCONNECTED)
      NextFetch();
    else
      m_fetch.Clear();
  }
}

void PasteboardEndpoint::HandleData(const KVMFRClipboardMessage& record,
  const std::vector<uint8_t>& data)
{
  if (!m_fetch.Active() || record.transfer != m_fetch.transfer)
    return;
  if (m_fetch.buffer.size() + data.size() > MAX_FETCH)
  {
    DEBUG_WARN("Clipboard: client data over %llu MiB ignored",
      (unsigned long long)(MAX_FETCH >> 20));
    KVMFRClipboardMessage cancel = NewRecord(KVMFR_CLIPBOARD_MESSAGE_CANCEL,
      m_generation);
    cancel.clipboardGeneration = record.clipboardGeneration;
    cancel.transfer = record.transfer;
    cancel.format   = record.format;
    cancel.token    = CLIPBOARD_ERROR_INVALID_DATA;
    QueueControl(cancel);
    NextFetch();
    return;
  }
  m_fetch.buffer.insert(m_fetch.buffer.end(), data.begin(), data.end());
  if (!(record.flags & KVMFR_CLIPBOARD_FLAG_END))
    return;

  NSData * result = [NSData dataWithBytes:m_fetch.buffer.data()
    length:m_fetch.buffer.size()];
  if (m_fetch.format == KVMFR_CLIPBOARD_FORMAT_TEXT)
    m_fetch.text = result;
  else
  {
    m_fetch.image = result;
    m_fetch.imageFormat = m_fetch.format;
  }
  NextFetch();
}

void PasteboardEndpoint::Process(Inbound& in)
{
  const KVMFRClipboardMessage& record = in.record;
  if (record.generation != m_generation)
    return;

  switch (record.type)
  {
    case KVMFR_CLIPBOARD_MESSAGE_OFFER:
      HandleOffer(record);
      break;
    case KVMFR_CLIPBOARD_MESSAGE_CLEAR:
      HandleClear(record);
      break;
    case KVMFR_CLIPBOARD_MESSAGE_REQUEST:
      HandleRequest(record);
      break;
    case KVMFR_CLIPBOARD_MESSAGE_DATA:
      HandleData(record, in.data);
      break;
    case KVMFR_CLIPBOARD_MESSAGE_CANCEL:
      HandleCancel(record);
      break;
    default:
      // File records: no files are offered or fetched, so none arrive for
      // live work.
      break;
  }
}

void PasteboardEndpoint::Thread()
{
  @autoreleasepool
  {
    PollPasteboard(true);
  }

  for (;;)
  {
    std::deque<Inbound> inbox;
    bool failed;
    {
      std::unique_lock<std::mutex> lock(m_inboxLock);
      m_inboxCond.wait_for(lock, std::chrono::milliseconds(POLL_MS),
        [this] { return m_stop || m_failed || m_kick || !m_inbox.empty(); });
      if (m_stop)
        break;
      inbox.swap(m_inbox);
      m_kick = false;
      failed = m_failed;
    }

    @autoreleasepool
    {
      if (failed)
      {
        Restart();
        PollPasteboard(true);
        continue;
      }

      for (Inbound& in : inbox)
        Process(in);
      PollPasteboard(false);
      Flush();
    }
  }
}

static CLGMPClipboardTransport * g_transport;
static PasteboardEndpoint * g_endpoint;

bool clipboard_setup(PLGMPHost host)
{
  if (g_transport)
    return true;
  g_transport = new CLGMPClipboardTransport(host);
  if (!g_transport->Initialize())
  {
    delete g_transport;
    g_transport = nullptr;
    return false;
  }
  return true;
}

bool clipboard_start(void)
{
  if (!g_transport)
    return false;
  if (g_endpoint)
    return true;
  g_endpoint = new PasteboardEndpoint(*g_transport);
  if (!g_endpoint->Start())
  {
    delete g_endpoint;
    g_endpoint = nullptr;
    return false;
  }
  DEBUG_INFO("Clipboard        : general pasteboard over LGMP");
  return true;
}

void clipboard_shutdown(void)
{
  if (g_endpoint)
  {
    g_endpoint->Stop();
    delete g_endpoint;
    g_endpoint = nullptr;
  }
  if (g_transport)
  {
    g_transport->DeInit();
    delete g_transport;
    g_transport = nullptr;
  }
}
