package com.example.carwithin

import org.junit.Assert.assertEquals
import org.junit.Assert.assertSame
import org.junit.Test

class OutputScaleModeTest {
    @Test
    fun switchingFromCropBackToAutoRestoresBasePresetScale() {
        val nwf150Base = checkNotNull(InstrumentModel.HONDA_NWF150.profile)
        assertEquals(StreamProfile.Scale.FIT, nwf150Base.scale())

        val cropped = resolveEffectiveProfile(nwf150Base, OutputScaleMode.CROP.scale)
        assertEquals(StreamProfile.Scale.CROP, cropped.scale())

        val reverted = resolveEffectiveProfile(nwf150Base, OutputScaleMode.AUTO.scale)
        assertSame(nwf150Base, reverted)
        assertEquals(StreamProfile.Scale.FIT, reverted.scale())
    }

    @Test
    fun switchingFromFitOrCropBackToAutoRestoresStretchPreset() {
        val stretchBase = checkNotNull(InstrumentModel.ZONGSHEN_RT250.profile)
        assertEquals(StreamProfile.Scale.STRETCH, stretchBase.scale())
        assertEquals(StreamProfile.Scale.FIT, resolveEffectiveProfile(stretchBase, OutputScaleMode.FIT.scale).scale())
        assertEquals(StreamProfile.Scale.CROP, resolveEffectiveProfile(stretchBase, OutputScaleMode.CROP.scale).scale())
        assertEquals(StreamProfile.Scale.STRETCH, resolveEffectiveProfile(stretchBase, OutputScaleMode.AUTO.scale).scale())
    }
}
