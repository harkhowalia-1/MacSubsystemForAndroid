#!/vendor/bin/sh
# Mac Android Subsystem - populate /dev/virtio-ports/<port-name> symlinks from
# /sys/class/virtio-ports/vport*p*/name and ensure mediacodec access permissions.

if [ ! -d /dev/virtio-ports ]; then
    mkdir -p /dev/virtio-ports
    chmod 0755 /dev/virtio-ports
fi

for sys_port in /sys/class/virtio-ports/vport*p*; do
    [ -e "${sys_port}/name" ] || continue
    port_name="$(cat "${sys_port}/name" 2>/dev/null)"
    [ -n "${port_name}" ] || continue
    dev_name="$(basename "${sys_port}")"
    dev_node="/dev/${dev_name}"
    if [ -c "${dev_node}" ]; then
        if [ "${port_name}" = "com.mas.videotoolbox" ]; then
            chown mediacodec:system "${dev_node}"
            chmod 0660 "${dev_node}"
        elif [ "${port_name}" = "com.mas.display" ]; then
            chown system:system "${dev_node}"
            chmod 0660 "${dev_node}"
        elif [ "${port_name}" = "com.mas.camera" ]; then
            chown cameraserver:camera "${dev_node}"
            chmod 0660 "${dev_node}"
        fi
        rm -f "/dev/virtio-ports/${port_name}"
        ln -s "${dev_node}" "/dev/virtio-ports/${port_name}"
    fi
done

# Switch QEMU OF_PMEM NVDIMM namespaces from block mode (/dev/block/pmem*) to
# Device DAX mode (/dev/dax*.0) with 2 MiB hugepage alignment and RAM-backed
# struct page metadata (`mode=ram`), giving guest HALs true zero-copy MAP_SHARED
# mmap() directly into host-shared physical RAM.
if [ -d /sys/bus/nd/drivers/dax_pmem ]; then
    for idx in 0 1 2 3; do
        ns="namespace${idx}.0"
        dax="dax${idx}.0"
        dax_dev="/dev/${dax}"
        [ -d "/sys/bus/nd/devices/${ns}" ] || continue

        if [ ! -c "${dax_dev}" ] && [ -d "/sys/bus/nd/devices/${dax}" ]; then
            if [ -e "/sys/bus/nd/drivers/nd_pmem/${ns}" ]; then
                echo "${ns}" > /sys/bus/nd/drivers/nd_pmem/unbind 2>/dev/null || true
            fi
            echo "00000000-0000-4000-8000-00000000000${idx}" > "/sys/bus/nd/devices/${dax}/uuid" 2>/dev/null || true
            echo "ram" > "/sys/bus/nd/devices/${dax}/mode" 2>/dev/null || true
            echo "2097152" > "/sys/bus/nd/devices/${dax}/align" 2>/dev/null || true
            echo "${ns}" > "/sys/bus/nd/devices/${dax}/namespace" 2>/dev/null || true
            echo "${dax}" > /sys/bus/nd/drivers/dax_pmem/bind 2>/dev/null || true
            # Wait briefly for ueventd to create /dev/dax<idx>.0
            for _ in 1 2 3 4 5 6 7 8 9 10; do
                [ -c "${dax_dev}" ] && break
                sleep 0.05
            done
        fi

        if [ -c "${dax_dev}" ]; then
            chown mediacodec:system "${dax_dev}"
            chmod 0660 "${dax_dev}"
        fi
    done
fi

for pmem_dev in /dev/block/pmem0 /dev/block/pmem1 /dev/block/pmem2 /dev/block/pmem3; do
    if [ -b "${pmem_dev}" ]; then
        chown mediacodec:system "${pmem_dev}"
        chmod 0660 "${pmem_dev}"
    fi
done
