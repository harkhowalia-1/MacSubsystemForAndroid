# Mac Android Subsystem - Product configuration for VideoToolbox hardware video
# Codec2 HAL and native raw-SHM display streaming (`mas-windowd`).

PRODUCT_PACKAGES += \
    vendor.mas.media.c2@1.0-service \
    media_codecs_mas.xml \
    mas_media_codecs_c2.xml \
    vt_ping_test \
    init.mas.vt.rc \
    init.mas.vt-ports.sh \
    vendor.mas.display@1.0-service \
    libmas_windowd_jni \
    mas_windowd \
    init.mas.windowd.rc

PRODUCT_COPY_FILES += \
    vendor/mas/codec2/ueventd.mas.rc:$(TARGET_COPY_OUT_VENDOR)/etc/ueventd.virtio.rc

BOARD_VENDOR_SEPOLICY_DIRS += \
    vendor/mas/codec2/sepolicy/vendor \
    vendor/mas/display/sepolicy/vendor

SYSTEM_EXT_PUBLIC_SEPOLICY_DIRS += \
    vendor/mas/display/sepolicy/system_ext/public

SYSTEM_EXT_PRIVATE_SEPOLICY_DIRS += \
    vendor/mas/display/sepolicy/system_ext/private
