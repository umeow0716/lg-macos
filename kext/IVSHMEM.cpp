// Exposes the ivshmem-plain shared memory BAR (BAR2) to user space so the
// Looking Glass host can map it with IOConnectMapMemory64().
#include <IOKit/IOService.h>
#include <IOKit/IOUserClient.h>
#include <IOKit/IOLib.h>
#include <IOKit/pci/IOPCIDevice.h>

class LGIVSHMEM : public IOService {
    OSDeclareDefaultStructors(LGIVSHMEM)
public:
    bool start(IOService *provider) override;
    void stop(IOService *provider) override;
    IODeviceMemory *sharedMemory() const { return memory; }
private:
    IOPCIDevice *pci {nullptr};
    IODeviceMemory *memory {nullptr};
};

class LGIVSHMEMUserClient : public IOUserClient {
    OSDeclareDefaultStructors(LGIVSHMEMUserClient)
public:
    bool start(IOService *provider) override;
    IOReturn clientClose() override;
    IOReturn clientMemoryForType(UInt32 type, IOOptionBits *options, IOMemoryDescriptor **memory) override;
private:
    LGIVSHMEM *owner {nullptr};
};

OSDefineMetaClassAndStructors(LGIVSHMEM, IOService)
OSDefineMetaClassAndStructors(LGIVSHMEMUserClient, IOUserClient)

bool LGIVSHMEM::start(IOService *provider) {
    if (!IOService::start(provider))
        return false;
    pci = OSDynamicCast(IOPCIDevice, provider);
    if (!pci)
        return false;
    pci->setMemoryEnable(true);
    memory = pci->getDeviceMemoryWithRegister(kIOPCIConfigBaseAddress2);
    if (!memory) {
        IOLog("LGIVSHMEM: BAR2 not found\n");
        return false;
    }
    memory->retain();
    setProperty("SharedMemorySize", memory->getLength(), 64);
    IOLog("LGIVSHMEM: BAR2 %llu MiB\n", memory->getLength() >> 20);
    registerService();
    return true;
}

void LGIVSHMEM::stop(IOService *provider) {
    OSSafeReleaseNULL(memory);
    IOService::stop(provider);
}

bool LGIVSHMEMUserClient::start(IOService *provider) {
    owner = OSDynamicCast(LGIVSHMEM, provider);
    return owner && IOUserClient::start(provider);
}

IOReturn LGIVSHMEMUserClient::clientClose() {
    terminate();
    return kIOReturnSuccess;
}

IOReturn LGIVSHMEMUserClient::clientMemoryForType(UInt32 type, IOOptionBits *options, IOMemoryDescriptor **memory) {
    if (type != 0 || !owner->sharedMemory())
        return kIOReturnBadArgument;
    owner->sharedMemory()->retain();
    *memory = owner->sharedMemory();
    *options = 0;
    return kIOReturnSuccess;
}
