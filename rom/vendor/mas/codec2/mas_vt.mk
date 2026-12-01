# Mac Android Subsystem - Product configuration for VideoToolbox hardware video
# transport & Codec2 HAL components.

PRODUCT_PACKAGES += \
    vendor.mas.media.c2@1.0-service \
    media_codecs_mas.xml \
    mas_media_codecs_c2.xml \
    vt_ping_test \
    init.mas.vt.rc \
    init.mas.vt-ports.sh

PRODUCT_COPY_FILES += \
    vendor/mas/codec2/ueventd.mas.rc:$(TARGET_COPY_OUT_VENDOR)/etc/ueventd.virtio.rc

BOARD_VENDOR_SEPOLICY_DIRS += \
    vendor/mas/codec2/sepolicy/vendor
