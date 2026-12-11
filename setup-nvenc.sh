#!/usr/bin/env bash
set -euo pipefail

# Default Jellyfin LXC config path (adjust if using Docker/custom path)
ENCODING_XML="/etc/jellyfin/encoding.xml"

if ! command -v nvidia-smi &> /dev/null; then
    echo "Error: nvidia-smi not found. Ensure NVIDIA drivers are installed and working inside the container."
    exit 1
fi

if [ ! -f "$ENCODING_XML" ]; then
    echo "Error: $ENCODING_XML not found. Start Jellyfin once to generate default configuration files."
    exit 1
fi

# Query GPU name and compute capability
GPU_NAME=$(nvidia-smi --query-gpu=name --format=csv,noheader | head -n 1 | xargs)
COMPUTE_CAP=$(nvidia-smi --query-gpu=compute_cap --format=csv,noheader | head -n 1 | xargs)

if [ -z "$COMPUTE_CAP" ]; then
    echo "Error: Could not read GPU compute capability from nvidia-smi."
    exit 1
fi

echo "Detected GPU: $GPU_NAME (Compute Capability $COMPUTE_CAP)"

# Helper for float comparison
gte() {
    awk -v n1="$1" -v n2="$2" 'BEGIN { exit !(n1 >= n2) }'
}

# Build supported decode codec list based on GPU generation
CODECS=("h264" "mpeg2video" "vc1")
HEVC_ENC="false"
AV1_ENC="false"

if gte "$COMPUTE_CAP" "5.2"; then
    CODECS+=("hevc")
fi

if gte "$COMPUTE_CAP" "6.0"; then
    CODECS+=("vp8" "vp9" "hevc10bit" "vp910bit")
    HEVC_ENC="true"
fi

if gte "$COMPUTE_CAP" "8.6"; then
    CODECS+=("av1" "av110bit")
fi

if gte "$COMPUTE_CAP" "8.9"; then
    AV1_ENC="true"
fi

# Format XML array for HardwareDecodingCodecs
CODEC_XML="  <HardwareDecodingCodecs>\n"
for codec in "${CODECS[@]}"; do
    CODEC_XML+="    <string>${codec}</string>\n"
done
CODEC_XML+="  </HardwareDecodingCodecs>"

echo "Stopping Jellyfin service..."
systemctl stop jellyfin || true

# Backup existing config
BACKUP_XML="${ENCODING_XML}.bak"
cp "$ENCODING_XML" "$BACKUP_XML"
echo "Backed up existing config to $BACKUP_XML"

# Update encoding.xml safely using awk
TMP_XML=$(mktemp)
awk -v codecs="$CODEC_XML" -v hevc_enc="$HEVC_ENC" -v av1_enc="$AV1_ENC" '
BEGIN { skip_codecs = 0 }
/<HardwareDecodingCodecs>/ { skip_codecs = 1; next }
/<\/HardwareDecodingCodecs>/ { skip_codecs = 0; next }
skip_codecs == 1 { next }
/<HardwareAccelerationType>/ { next }
/<EnableHardwareEncoding>/ { next }
/<EnableEnhancedNvdecDecoder>/ { next }
/<AllowHevcEncoding>/ { next }
/<AllowAv1Encoding>/ { next }
/<EnableTonemapping>/ { next }
/<TonemappingAlgorithm>/ { next }
/<\/EncodingOptions>/ {
    print "  <HardwareAccelerationType>nvenc</HardwareAccelerationType>"
    print "  <EnableHardwareEncoding>true</EnableHardwareEncoding>"
    print "  <EnableEnhancedNvdecDecoder>true</EnableEnhancedNvdecDecoder>"
    print "  <AllowHevcEncoding>" hevc_enc "</AllowHevcEncoding>"
    print "  <AllowAv1Encoding>" av1_enc "</AllowAv1Encoding>"
    print "  <EnableTonemapping>true</EnableTonemapping>"
    print "  <TonemappingAlgorithm>bt2390</TonemappingAlgorithm>"
    printf "%b\n", codecs
}
{ print }
' "$ENCODING_XML" > "$TMP_XML"

mv "$TMP_XML" "$ENCODING_XML"
chown jellyfin:jellyfin "$ENCODING_XML" 2>/dev/null || true

echo "Starting Jellyfin service..."
systemctl start jellyfin || true

echo ""
echo "Configuration complete!"
echo "  - Hardware Acceleration: nvenc"
echo "  - Hardware Decoding Codecs: ${CODECS[*]}"
echo "  - HEVC Encoding: $HEVC_ENC"
echo "  - AV1 Encoding: $AV1_ENC"
