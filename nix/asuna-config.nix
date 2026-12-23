{ homeDirectory }: {
  asuna = {
    assistant_name = "Asuna";
    wake_word = "hey_jarvis";

    vault_path = "${homeDirectory}/Documents/Obsidian/Asuna";
    persona_prompt = "${homeDirectory}/.config/asuna/persona.md";

    # Default landing spot for files Asuna creates, and always a search
    # root for send_file. Kept separate from vault_path deliberately: the
    # vault has its own carefully-scoped read/write boundary
    # (fs_read_exclude_paths, Tier 1's read-only Memory/Long-Term), and
    # generated/fetched files shouldn't have to navigate that boundary or
    # get swept into Obsidian's indexing.
    files_dir = "${homeDirectory}/Asuna";
    # Extra folders send_file/list_files may search, beyond files_dir
    # (which is always included). Colon-separated at the env-var layer.
    extra_search_dirs = [
      "${homeDirectory}/Downloads"
      "${homeDirectory}/Documents"
      "${homeDirectory}/Pictures"
    ];

    voice_model = "en_US-libritts_r-medium";
    whisper_model = "tiny";
    whisper_lang = "en";

    # === Avatar ===
    # The VRM model the daemon serves at /api/avatar/vrm (bearer-auth).
    # Deployed beside the avatar page under ~/.config/asuna/avatar/.
    vrm_model = "${homeDirectory}/.config/asuna/avatar/asuna.vrm";

    # === RVC voice conversion (piper's WAV -> Asuna's voice) ===
    #
    # The daemon speaks to the warm asuna-rvc service over loopback; the RVC
    # unit itself needs the voice model, its FAISS index and the HuBERT/rmvpe
    # assets. The .pth and .index are unzipped from YuukiAsuna.zip by the Nix
    # activation; the assets are downloaded on first start.
    rvc_enabled = true;
    rvc_url = "http://127.0.0.1:5067/convert";
    # CPU RVC runs about 10x slower than realtime on this laptop, so a long
    # reply can take minutes; the daemon falls back to piper only on failure.
    rvc_timeout_seconds = 300;
    rvc_model = "${homeDirectory}/.local/share/asuna/rvc/models/YuukiAsuna.pth";
    rvc_index = "${homeDirectory}/.local/share/asuna/rvc/models/added_IVF281_Flat_nprobe_1_YuukiAsuna_v2.index";
    rvc_assets = "${homeDirectory}/.local/share/asuna/rvc/assets";
    # Quality knobs (design defaults): rmvpe pitch tracking, half-strength
    # index blend, 0.33 protect for consonants, no transposition.
    rvc_f0_method = "rmvpe";
    rvc_index_rate = 0.5;
    rvc_protect = 0.33;
    rvc_pitch = 0;

    opencode_model = "opencode/deepseek-v4.1-flash-free";
    ollama_model = "qwen2.5:3b";

    # OpenCode v2 servers answer only after HTTP basic auth (username fixed
    # to "opencode"); with no OPENCODE_SERVER_PASSWORD set they generate a
    # fresh random one at every start — which the daemon can't know. One
    # constant here is shared by both server wrappers and the companion
    # daemon (exported as OPENCODE_SERVER_PASSWORD, read as
    # ASUNA_OPENCODE_PASSWORD). Only a localhost-only constant, not a secret:
    # both servers bind 127.0.0.1 and Asuna's own auth still guards its API.
    opencode_password = "asuna-local";

    # Hard cap on how long a single message turn may run before the daemon
    # gives up (guards against a stuck turn tying up the session). Asuna
    # tasks legitimately need more than the old flat 5 minutes.
    turn_timeout_seconds = 900;

    # How long the daemon waits for someone to answer a Tier 1 permission
    # prompt before rejecting it on the user's behalf. Short on purpose: a
    # permission is a tool call blocking mid-turn, and Tier 1 runs headless on
    # voice hotkey and the wake word, where nobody may be watching to click
    # Approve. Too long and the turn just hangs; this is the knob that stops
    # `bash: "ask"` (which the Zen free tier requires — see asuna.nix) from
    # turning into the 900s stall that `deny` existed to avoid.
    permission_timeout_seconds = 90;

    session_idle_timeout_minutes = 10;
    memory_prune_days = 14;

    audio_input = "alsa_input.pci-0000_00_1f.3-platform-skl_hda_dsp_generic.HiFi__hw_sofhdadsp__source";

    remote_token = "REPLACED_BY_SOPS";
    elevate_token = "REPLACED_BY_SOPS";
    gate_password = "goharumer";

    fs_read_exclude_paths = [
      ".ssh"
      ".gnupg"
      ".config/sops"
      ".config/opencode"
      ".password-store"
      ".local/share/keyrings"
      ".local/share/Trash"
      ".mozilla"
      ".env"
      ".envrc"
      "Documents/Obsidian/Asuna/Memory/Long-Term"
    ];
    # NOTE: consumed by the daemon's Drive feature
    # (daemon/asuna_companion/drive.py, a full $HOME
    # filesystem browser) via ASUNA_FS_READ_EXCLUDE, colon-joined at the
    # env-var layer same as extra_search_dirs above — every path here is
    # hidden from Drive listings and blocked from direct navigation,
    # upload-into, and delete, regardless of a leading dot.
  };
}
