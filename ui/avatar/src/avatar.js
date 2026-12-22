// The VRM model: loading, VRM 0.x compatibility, and the idle behaviours
// (blink, head sway, eye tracking, mouth expression).
//
// Loading goes through fetch rather than loader.load() because the daemon
// serves the VRM behind bearer auth - the loader would have no way to send the
// Authorization header - so the bytes are fetched here and handed to
// loader.parse().
import { GLTFLoader } from "three/addons/loaders/GLTFLoader.js";
import { VRMLoaderPlugin, VRMUtils } from "@pixiv/three-vrm";
import { blinkAmount, nextBlinkDelay } from "./pure.js";

const BLINK_MS = 120;
// The model is a VRoid T-pose. These are rotations on the NORMALIZED humanoid
// bones, whose rest rotations are identity by construction, so they are set as
// absolute values: ~75 deg down for the upper arms, a slight inward and forward
// bend at the elbows. Tuned against the actual model with a screenshot.
const ARM_DOWN = 1.3;
const ELBOW_IN = 0.18;
const ELBOW_FORWARD = 0.15;

export function createAvatar({ scene, camera }) {
  let vrm = null;
  let disposed = false;
  let time = 0;
  let mouth = 0;
  let blinkT = -1;
  let blinkWait = nextBlinkDelay();

  const loader = new GLTFLoader();
  loader.register((parser) => new VRMLoaderPlugin(parser));

  // Lower the arms out of the T-pose. VRM 0.x and 1.0 share this: the
  // normalized rig is a canonical T-pose either way.
  function relaxArms(v) {
    const humanoid = v.humanoid;
    if (!humanoid) return;
    // Signs are in the model's LOCAL space, and a VRM 0.x model faces -Z there
    // (rotateVRM0 turns the whole scene around afterwards), so its left arm is
    // on -X. A positive rotation around Z takes -X down; the mirror takes +X
    // down with a negative one. Elbows bend toward the character's front (-Z).
    const pose = [
      ["leftUpperArm", "z", ARM_DOWN],
      ["rightUpperArm", "z", -ARM_DOWN],
      ["leftLowerArm", "z", ELBOW_IN],
      ["rightLowerArm", "z", -ELBOW_IN],
      ["leftLowerArm", "y", -ELBOW_FORWARD],
      ["rightLowerArm", "y", ELBOW_FORWARD],
    ];
    for (const [name, axis, angle] of pose) {
      const bone = humanoid.getNormalizedBoneNode(name);
      if (bone) bone.rotation[axis] = angle;
    }
  }

  async function load(url, token) {
    const response = await fetch(url, {
      headers: token ? { Authorization: `Bearer ${token}` } : {},
    });
    if (!response.ok) throw new Error(`VRM request failed: HTTP ${response.status}`);
    const bytes = await response.arrayBuffer();
    if (disposed) return null;
    const gltf = await new Promise((resolve, reject) => loader.parse(bytes, "", resolve, reject));
    if (disposed) return null;
    const v = gltf.userData.vrm;
    if (!v) throw new Error("the file is not a VRM");

    // VRM 0.x faces away from the camera compared to 1.0; this turns it
    // around (it sets scene.rotation.y = PI). 1.0 models are untouched.
    if (v.meta?.metaVersion === "0") VRMUtils.rotateVRM0(v);
    // Skinned meshes keep their bind-pose bounds, so a blink or a head turn
    // can cull them at the screen edge. Cheap scene, always draw it.
    v.scene.traverse((object) => { object.frustumCulled = false; });
    relaxArms(v);

    if (v.lookAt) v.lookAt.target = camera;
    scene.add(v.scene);
    vrm = v;
    return v;
  }

  function setMouth(value) {
    mouth = Math.min(1, Math.max(0, value));
  }

  function update(dt) {
    if (!vrm) return;
    time += dt;
    const humanoid = vrm.humanoid;
    if (humanoid) {
      // Tiny sine sway, different periods so it never looks like one
      // oscillation repeated. Normalized rest rotations are identity, so
      // these are absolute values rather than deltas.
      const neck = humanoid.getNormalizedBoneNode("neck");
      const head = humanoid.getNormalizedBoneNode("head");
      if (neck) {
        neck.rotation.set(Math.sin(time * 0.37) * 0.02, Math.sin(time * 0.5) * 0.04,
          Math.sin(time * 0.23) * 0.015);
      }
      if (head) {
        head.rotation.set(Math.sin(time * 0.7) * 0.02, Math.sin(time * 0.43) * 0.05,
          Math.sin(time * 0.91) * 0.01);
      }
    }

    const expressions = vrm.expressionManager;
    if (expressions) {
      if (blinkT < 0) {
        blinkWait -= dt * 1000;
        if (blinkWait <= 0) {
          blinkT = 0;
          blinkWait = nextBlinkDelay();
        }
      } else {
        blinkT += dt * 1000;
        const progress = blinkT / BLINK_MS;
        expressions.setValue("blink", progress >= 1 ? 0 : blinkAmount(progress));
        if (progress >= 1) blinkT = -1;
      }
      expressions.setValue("aa", mouth);
    }

    vrm.update(dt);
  }

  function dispose() {
    disposed = true;
    if (vrm) {
      scene.remove(vrm.scene);
      VRMUtils.deepDispose(vrm.scene);
      vrm = null;
    }
  }

  return { load, update, setMouth, dispose };
}
