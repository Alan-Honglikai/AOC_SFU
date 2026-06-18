`timescale 1ns/1ps
package sfu_pkg;

  // Data representation parameters
  localparam int DATA_WIDTH = 16;
  localparam int FRAC_WIDTH = 8;

  // Fixed-point clamp limits
  localparam logic signed [DATA_WIDTH-1:0] MAX_FIXED = 16'h7FFF; // 32767
  localparam logic signed [DATA_WIDTH-1:0] MIN_FIXED = 16'h8000; // -32768

  // GELU NPLA Boundaries (13 boundaries defining 12 intervals)
  localparam int GELU_NUM_INTERVALS = 12;
  localparam logic signed [DATA_WIDTH-1:0] GELU_BOUNDS [0:GELU_NUM_INTERVALS] = '{
    16'hFC00, // -4.0
    16'hFD00, // -3.0
    16'hFE00, // -2.0
    16'hFE80, // -1.5
    16'hFF00, // -1.0
    16'hFF80, // -0.5
    16'h0000, //  0.0
    16'h0080, //  0.5
    16'h0100, //  1.0
    16'h0180, //  1.5
    16'h0200, //  2.0
    16'h0300, //  3.0
    16'h0400  //  4.0
  };

  // GELU NPLA LUT coefficients (k, r)
  localparam logic signed [DATA_WIDTH-1:0] GELU_LUT_K [0:GELU_NUM_INTERVALS-1] = '{
    16'hFFFF, 16'hFFF5, 16'hFFE4, 16'hFFE2, 16'h0002, 16'h004f,
    16'h00b1, 16'h00fe, 16'h011e, 16'h011c, 16'h010b, 16'h0101
  };
  
  localparam logic signed [DATA_WIDTH-1:0] GELU_LUT_R [0:GELU_NUM_INTERVALS-1] = '{
    16'h0000, 16'hFFFF, 16'hFFF4, 16'hFFE6, 16'hFFD7, 16'hFFD9,
    16'h0000, 16'h0059, 16'h00D7, 16'h0166, 16'h01F4, 16'h02FF
  };

  // Unified GELU NPLA parameters including underflow and overflow
  localparam int GELU_UNIFIED_INTERVALS = 14;
  localparam logic signed [DATA_WIDTH-1:0] GELU_UNIFIED_BOUNDS [0:GELU_UNIFIED_INTERVALS] = '{
    16'h8000, // -infinity (min signed value)
    16'hFC00, // -4.0
    16'hFD00, // -3.0
    16'hFE00, // -2.0
    16'hFE80, // -1.5
    16'hFF00, // -1.0
    16'hFF80, // -0.5
    16'h0000, //  0.0
    16'h0080, //  0.5
    16'h0100, //  1.0
    16'h0180, //  1.5
    16'h0200, //  2.0
    16'h0300, //  3.0
    16'h0400, //  4.0
    16'h7FFF  // +infinity (max signed value)
  };

  localparam logic signed [DATA_WIDTH-1:0] GELU_UNIFIED_K [0:GELU_UNIFIED_INTERVALS-1] = '{
    16'h0000, // underflow: k = 0
    16'hFFFF, 16'hFFF5, 16'hFFE4, 16'hFFE2, 16'h0002, 16'h004f,
    16'h00b1, 16'h00fe, 16'h011e, 16'h011c, 16'h010b, 16'h0101,
    16'h0100  // overflow: k = 1.0 (Q8.8)
  };
  
  localparam logic signed [DATA_WIDTH-1:0] GELU_UNIFIED_R [0:GELU_UNIFIED_INTERVALS-1] = '{
    16'h0000, // underflow: r = 0
    16'h0000, 16'hFFFF, 16'hFFF4, 16'hFFE6, 16'hFFD7, 16'hFFD9,
    16'h0000, 16'h0059, 16'h00D7, 16'h0166, 16'h01F4, 16'h02FF,
    16'h0400  // overflow: r = 4.0 (Q8.8)
  };

  // Softmax Base-2 Pow2 LPW Segment parameters (4 segments for F in [0, 1))
  localparam int LPW_NUM_SEGMENTS = 4;
  localparam logic signed [DATA_WIDTH-1:0] LPW_LUT_K [0:LPW_NUM_SEGMENTS-1] = '{
    16'h00c2, 16'h00e6, 16'h0112, 16'h0146
  };
  
  localparam logic signed [DATA_WIDTH-1:0] LPW_LUT_R [0:LPW_NUM_SEGMENTS-1] = '{
    16'h0100, 16'h0130, 16'h016a, 16'h01af
  };

  // PLF Unit 4 Boundaries (9 boundaries defining 8 intervals)
  localparam int PLF4_NUM_INTERVALS = 8;
  localparam logic signed [DATA_WIDTH-1:0] PLF4_BOUNDS [0:PLF4_NUM_INTERVALS] = '{
    16'h0020, // 0.125
    16'h0040, // 0.25
    16'h0080, // 0.5
    16'h0100, // 1.0
    16'h0200, // 2.0
    16'h0400, // 4.0
    16'h0800, // 8.0
    16'h0C00, // 12.0
    16'h1000  // 16.0
  };

  // PLF Unit 4 LUT: 1/x (Softmax)
  localparam logic signed [DATA_WIDTH-1:0] PLF4_DIV_K [0:PLF4_NUM_INTERVALS-1] = '{
    16'hE000, 16'hF800, 16'hFE00, 16'hFF80, 16'hFFE0, 16'hFFF8, 16'hFFFD, 16'hFFFF
  };
  
  localparam logic signed [DATA_WIDTH-1:0] PLF4_DIV_R [0:PLF4_NUM_INTERVALS-1] = '{
    16'h0800, 16'h0400, 16'h0200, 16'h0100, 16'h0080, 16'h0040, 16'h0020, 16'h0015
  };

  // PLF Unit 4 LUT: 1/sqrt(x) (LayerNorm)
  localparam logic signed [DATA_WIDTH-1:0] PLF4_RSQRT_K [0:PLF4_NUM_INTERVALS-1] = '{
    16'hF95F, 16'hFDA8, 16'hFF2C, 16'hFFB5, 16'hFFE5, 16'hFFF7, 16'hFFFC, 16'hFFFE
  };
  
  localparam logic signed [DATA_WIDTH-1:0] PLF4_RSQRT_R [0:PLF4_NUM_INTERVALS-1] = '{
    16'h02D4, 16'h0200, 16'h016A, 16'h0100, 16'h00B5, 16'h0080, 16'h005B, 16'h004A
  };

  // Fixed-point Multiplication with Clamping Helper
  function automatic signed [DATA_WIDTH-1:0] fp_mul(
      input signed [DATA_WIDTH-1:0] a,
      input signed [DATA_WIDTH-1:0] b
  );
    logic signed [(2*DATA_WIDTH)-1:0] prod;
    logic signed [DATA_WIDTH-1:0] res;
    begin
      prod = a * b;
      // Arithmetic shift right to scale back Q8.8 * Q8.8 -> Q16.16 to Q8.8
      prod = prod >>> FRAC_WIDTH;
      
      // Clamp detection
      if (prod > $signed(MAX_FIXED)) begin
        res = MAX_FIXED;
      end else if (prod < $signed(MIN_FIXED)) begin
        res = MIN_FIXED;
      end else begin
        res = prod[DATA_WIDTH-1:0];
      end
      return res;
    end
  endfunction

endpackage
