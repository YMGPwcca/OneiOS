/* SPDX-License-Identifier: MIT */
/* A non-disruptive capability probe. Never opens guest images, KGSL
 * contexts or SurfaceControl layers. No production zero-copy claim. */
#include "buffer_probe.h"
#include <stdio.h>
#ifdef __ANDROID__
#include <android/hardware_buffer.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>
#define VK_USE_PLATFORM_ANDROID_KHR
#include <vulkan/vulkan.h>

struct format { const char *name; uint32_t ahb; VkFormat vk; };
static const struct format formats[] = {
    {"rgba8888", AHARDWAREBUFFER_FORMAT_R8G8B8A8_UNORM, VK_FORMAT_R8G8B8A8_UNORM},
    {"bgra8888", 5, VK_FORMAT_B8G8R8A8_UNORM},
    {"rgba16f", AHARDWAREBUFFER_FORMAT_R16G16B16A16_FLOAT, VK_FORMAT_R16G16B16A16_SFLOAT}
};

static void ahb_probe(const struct format *f, uint32_t w, uint32_t h)
{
    AHardwareBuffer_Desc want = { .width=w, .height=h, .layers=1, .format=f->ahb,
        .usage=AHARDWAREBUFFER_USAGE_GPU_SAMPLED_IMAGE | AHARDWAREBUFFER_USAGE_GPU_COLOR_OUTPUT |
               AHARDWAREBUFFER_USAGE_COMPOSER_OVERLAY };
    int supported = AHardwareBuffer_isSupported(&want);
    AHardwareBuffer *a=NULL, *b=NULL;
    int allocated=supported ? AHardwareBuffer_allocate(&want,&a) : -1;
    int sockets[2]={-1,-1};
    bool passed=false;
    AHardwareBuffer_Desc got={0};
    if (!allocated && a) {
        AHardwareBuffer_describe(a,&got);
        if (!socketpair(AF_UNIX,SOCK_STREAM|SOCK_CLOEXEC,0,sockets) &&
            !AHardwareBuffer_sendHandleToUnixSocket(a,sockets[0]) &&
            !AHardwareBuffer_recvHandleFromUnixSocket(sockets[1],&b) && b) {
            AHardwareBuffer_Desc other={0};
            AHardwareBuffer_describe(b,&other);
            passed=got.width==w && got.height==h && got.layers==1 && got.format==f->ahb &&
                other.width==got.width && other.height==got.height && other.layers==got.layers &&
                other.format==got.format && other.usage==got.usage && other.stride==got.stride;
        }
    }
    printf("AHB_PROBE format=%s size=%ux%u usage=%llu supported=%d alloc_rc=%d stride=%u socket_roundtrip=%d\n",
           f->name,w,h,(unsigned long long)want.usage,supported,allocated,got.stride,(int)passed);
    if (sockets[0]>=0) close(sockets[0]);
    if (sockets[1]>=0) close(sockets[1]);
    if (b) AHardwareBuffer_release(b);
    if (a) AHardwareBuffer_release(a);
}
static bool has_ext(VkExtensionProperties *p,uint32_t n,const char *name)
{
    for(uint32_t i=0;i<n;i++) if(!strcmp(p[i].extensionName,name)) return true;
    return false;
}
static void image_query(VkPhysicalDevice dev, const struct format *f,
                        VkExternalMemoryHandleTypeFlagBits handle, VkImageTiling tiling, const char *kind)
{
    VkPhysicalDeviceExternalImageFormatInfo ext={
        .sType=VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_EXTERNAL_IMAGE_FORMAT_INFO,.handleType=handle};
    VkPhysicalDeviceImageFormatInfo2 info={
        .sType=VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_IMAGE_FORMAT_INFO_2,.pNext=&ext,.format=f->vk,
        .type=VK_IMAGE_TYPE_2D,.tiling=tiling,
        .usage=VK_IMAGE_USAGE_SAMPLED_BIT|VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT};
    VkExternalImageFormatProperties props={.sType=VK_STRUCTURE_TYPE_EXTERNAL_IMAGE_FORMAT_PROPERTIES};
    VkImageFormatProperties2 out={.sType=VK_STRUCTURE_TYPE_IMAGE_FORMAT_PROPERTIES_2,.pNext=&props};
    VkResult rc=vkGetPhysicalDeviceImageFormatProperties2(dev,&info,&out);
    VkExternalMemoryProperties x=props.externalMemoryProperties;
    printf("VULKAN_EXTERNAL_IMAGE format=%s handle=%s tiling=%s result=%d importable=%d exportable=%d dedicated_only=%d compatible=%x\n",
        f->name,kind,tiling==VK_IMAGE_TILING_LINEAR?"linear":"optimal",(int)rc,
        rc==VK_SUCCESS && !!(x.externalMemoryFeatures&VK_EXTERNAL_MEMORY_FEATURE_IMPORTABLE_BIT),
        rc==VK_SUCCESS && !!(x.externalMemoryFeatures&VK_EXTERNAL_MEMORY_FEATURE_EXPORTABLE_BIT),
        rc==VK_SUCCESS && !!(x.externalMemoryFeatures&VK_EXTERNAL_MEMORY_FEATURE_DEDICATED_ONLY_BIT),
        rc==VK_SUCCESS ? x.compatibleHandleTypes : 0u);
}
static void vk_probe(void)
{
    VkApplicationInfo app={.sType=VK_STRUCTURE_TYPE_APPLICATION_INFO,.pApplicationName="OneiOS buffer probe",
                           .apiVersion=VK_API_VERSION_1_1};
    VkInstanceCreateInfo ci={.sType=VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,.pApplicationInfo=&app};
    VkInstance instance=VK_NULL_HANDLE;
    VkResult rc=vkCreateInstance(&ci,NULL,&instance);
    if(rc!=VK_SUCCESS){printf("VULKAN_PROBE=UNAVAILABLE rc=%d\n",(int)rc);return;}
    VkPhysicalDevice devices[16];
    uint32_t n=16;
    rc=vkEnumeratePhysicalDevices(instance,&n,devices);
    if(rc!=VK_SUCCESS){printf("VULKAN_PROBE=UNAVAILABLE rc=%d\n",(int)rc);goto done;}
    VkPhysicalDevice selected=VK_NULL_HANDLE;
    unsigned matches=0;
    for(uint32_t i=0;i<n;i++){
        VkPhysicalDeviceProperties p;
        vkGetPhysicalDeviceProperties(devices[i],&p);
        printf("VULKAN_DEVICE vendor=%04x device=%04x api=%u name=%s\n",
               p.vendorID,p.deviceID,p.apiVersion,p.deviceName);
        if(p.vendorID==0x5143u && p.apiVersion>=VK_API_VERSION_1_1){selected=devices[i];matches++;}
    }
    if(matches!=1){printf("VULKAN_PROBE=UNQUALIFIED qualcomm_matches=%u\n",matches);goto done;}
    uint32_t count=0;
    if(vkEnumerateDeviceExtensionProperties(selected,NULL,&count,NULL)!=VK_SUCCESS || count>1024 || !count)goto done;
    VkExtensionProperties *ext=calloc(count,sizeof(*ext));
    if(!ext)goto done;
    rc=vkEnumerateDeviceExtensionProperties(selected,NULL,&count,ext);
    if(rc==VK_SUCCESS){
        bool ahb=has_ext(ext,count,"VK_ANDROID_external_memory_android_hardware_buffer");
        bool dma=has_ext(ext,count,"VK_EXT_external_memory_dma_buf")&&has_ext(ext,count,"VK_KHR_external_memory_fd");
        bool modifier=has_ext(ext,count,"VK_EXT_image_drm_format_modifier");
        printf("VULKAN_EXTERNAL_EXTENSIONS ahb=%d dma_buf=%d drm_modifier=%d\n",ahb,dma,modifier);
        for(size_t i=0;i<sizeof formats/sizeof formats[0];i++){
            if(ahb)image_query(selected,&formats[i],VK_EXTERNAL_MEMORY_HANDLE_TYPE_ANDROID_HARDWARE_BUFFER_BIT_ANDROID,VK_IMAGE_TILING_OPTIMAL,"ahb");
            if(dma)image_query(selected,&formats[i],VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT,VK_IMAGE_TILING_LINEAR,"dma_buf");
        }
    }
    free(ext);
done:
    vkDestroyInstance(instance,NULL);
}
int xhd_buffer_probe(void)
{
    for(size_t i=0;i<sizeof formats/sizeof formats[0];i++){
        ahb_probe(&formats[i],720,1560);
        ahb_probe(&formats[i],1080,2340);
    }
    vk_probe();
    puts("ZERO_COPY=NOT_QUALIFIED; AHB_ALLOCATION_AND_HANDLE_ROUNDTRIP_ONLY; VULKAN_CAPABILITIES_NOT_IMPORT_OR_PRESENT");
    puts("FRAMEWORK_STOP=NO DEVICE_PERSISTENT_WRITES=NONE");
    return 0;
}
#else
int xhd_buffer_probe(void)
{
    puts("BUFFER_PROBE=ANDROID_ONLY; ZERO_COPY=NOT_QUALIFIED");
    return 2;
}
#endif
