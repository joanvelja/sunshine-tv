<script setup>
import { ref } from 'vue'
import Checkbox from "../../../Checkbox.vue";

const props = defineProps({
  platform: String,
  config: Object,
})

const config = ref(props.config)
</script>

<template>
  <div id="videotoolbox-encoder" class="config-page">
    <!-- Presets -->
    <div class="mb-3">
      <label for="vt_coder" class="form-label">{{ $t('config.vt_coder') }}</label>
      <select id="vt_coder" class="form-select" v-model="config.vt_coder">
        <option value="auto">{{ $t('_common.auto') }}</option>
        <option value="cabac">{{ $t('config.coder_cabac') }}</option>
        <option value="cavlc">{{ $t('config.coder_cavlc') }}</option>
      </select>
    </div>
    <Checkbox class="mb-3"
              id="vt_realtime"
              desc=""
              locale-prefix="config"
              v-model="config.vt_realtime"
              default="true"
    ></Checkbox>
    <div class="mb-3">
      <label for="vt_chroma_filter" class="form-label">{{ $t('config.vt_chroma_filter') }}</label>
      <select id="vt_chroma_filter" class="form-select" v-model="config.vt_chroma_filter">
        <option value="sharp">{{ $t('config.vt_chroma_filter_sharp') }}</option>
        <option value="sharp_linear">{{ $t('config.vt_chroma_filter_sharp_linear') }}</option>
        <option value="box">{{ $t('config.vt_chroma_filter_box') }}</option>
      </select>
      <div class="form-text">{{ $t('config.vt_chroma_filter_desc') }}</div>
    </div>
    <div class="mb-3" v-if="config.vt_chroma_filter === 'sharp_linear'">
      <label for="sharp_eotf" class="form-label">{{ $t('config.sharp_eotf') }}</label>
      <select id="sharp_eotf" class="form-select" v-model="config.sharp_eotf">
        <option value="srgb">{{ $t('config.sharp_eotf_srgb') }}</option>
        <option value="gamma22">{{ $t('config.sharp_eotf_gamma22') }}</option>
        <option value="gamma24">{{ $t('config.sharp_eotf_gamma24') }}</option>
        <option value="bt709">{{ $t('config.sharp_eotf_bt709') }}</option>
      </select>
      <div class="form-text">{{ $t('config.sharp_eotf_desc') }}</div>
    </div>
  </div>
</template>
