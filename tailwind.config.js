/** @type {import('tailwindcss').Config} */

// The primary colour comes from CSS variables, which default to Tailwind's
// orange in assets/css/tailwind.css and can be replaced at run time.
const primaryShades = [50, 100, 200, 300, 400, 500, 600, 700, 800, 900, 950];

module.exports = {
  content: [
    "./views/**/*.erb",
    "./assets/**/*.js",
    "./helpers/*.rb",
  ],
  theme: {
    extend: {
      colors: {
        primary: Object.fromEntries(primaryShades.map(shade => [shade, `rgb(var(--color-primary-${shade}) / <alpha-value>)`])),
      },
      keyframes: {
        flash: {
          '0%, 100%': { backgroundColor: 'transparent' },
          '50%': { backgroundColor: '#fef08a' },
        }
      },
      animation: {
        flash: 'flash 1s ease-in-out infinite',
      }
    },
  },
  plugins: [
    require('@tailwindcss/forms'),
    require('@tailwindcss/typography'),
  ],
  safelist: [
    ...[...Array(101).keys()].flatMap(i => `w-[${i}%]`),
    {
      pattern: /bg-[a-z]+-500/,
    },
    ...['text-blue-600', 'text-green-400', 'text-amber-400', 'text-red-400',
    'text-sky-300', 'text-emerald-600', 'text-orange-500'],
    'transition-colors',
    'duration-1000',
    'border-red-500'
  ]
}
